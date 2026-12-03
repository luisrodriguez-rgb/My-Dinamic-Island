import AppKit
import AudioEngine
import Bridge
import Darwin
import SwiftUI
import UI

/// Floating borderless panel used when the menu bar status item is hidden behind a MacBook notch
/// or menu-bar overflow manager, ensuring `open MySound.app` always presents the mixer visibly.
@MainActor
private final class FloatingMixerPanel: NSPanel {
    var onEscapeOrResign: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapeOrResign?()
    }
}

/// Application delegate managing the menu bar item, popover/fallback panel presentation,
/// POSIX signal cleanup, and deterministic CoreAudio teardown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let viewModel: MixerViewModel

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var fallbackPanel: FloatingMixerPanel?
    private var signalSources: [DispatchSourceSignal] = []

    override init() {
        self.viewModel = MixerViewModel(
            audioController: CoreAudioController(),
            bridgeService: WebSocketBridgeServer()
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        installSignalHandlers()
        setupStatusItem()
        viewModel.start()

        // Open immediately on launch so the user sees the mixer even before locating the menu bar icon.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.showMixer()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMixer()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelSignalHandlers()
        closeMixer()
        viewModel.stop()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === fallbackPanel else {
            return
        }
        fallbackPanel?.orderOut(nil)
    }

    // MARK: - Status Item & Popover

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "slider.horizontal.3",
                accessibilityDescription: "My-Sound"
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = "My-Sound — Mezclador de volumen por app y pestaña"
            button.target = self
            button.action = #selector(toggleMixer(_:))
        }
        self.statusItem = item
    }

    @objc
    private func toggleMixer(_ sender: AnyObject?) {
        if isMixerVisible {
            closeMixer()
        } else {
            showMixer()
        }
    }

    private var isMixerVisible: Bool {
        (popover?.isShown == true) || (fallbackPanel?.isVisible == true)
    }

    private func showMixer() {
        NSApplication.shared.activate(ignoringOtherApps: true)

        if let button = statusItem?.button, isStatusItemVisiblyExposed(button) {
            fallbackPanel?.orderOut(nil)
            let pop = ensurePopover()
            if !pop.isShown {
                pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                pop.contentViewController?.view.window?.makeKey()
            }
            return
        }

        popover?.performClose(nil)
        showFallbackPanel()
    }

    private func closeMixer() {
        popover?.performClose(nil)
        fallbackPanel?.orderOut(nil)
    }

    private func ensurePopover() -> NSPopover {
        if let existing = popover {
            return existing
        }
        let hosting = makeHostingController()
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = hosting
        self.popover = pop
        return pop
    }

    private func showFallbackPanel() {
        let panel = ensureFallbackPanel()
        positionTopRight(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    private func ensureFallbackPanel() -> FloatingMixerPanel {
        if let existing = fallbackPanel {
            return existing
        }
        let hosting = makeHostingController()
        let fitting = hosting.sizeThatFits(in: CGSize(width: 380, height: 540))
        let panel = FloatingMixerPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: max(380, fitting.width),
                height: max(280, min(540, fitting.height))
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .moveToActiveSpace]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        panel.contentViewController = hosting
        if let contentView = panel.contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = 12
            contentView.layer?.masksToBounds = true
        }
        panel.onEscapeOrResign = { [weak panel] in
            panel?.orderOut(nil)
        }
        self.fallbackPanel = panel
        return panel
    }

    private func makeHostingController() -> NSHostingController<MixerPopoverView> {
        let hosting = NSHostingController(rootView: MixerPopoverView(viewModel: viewModel))
        hosting.sizingOptions = .preferredContentSize
        return hosting
    }

    private func isStatusItemVisiblyExposed(_ button: NSStatusBarButton) -> Bool {
        guard let window = button.window,
              window.isVisible,
              window.occlusionState.contains(.visible),
              window.frame.width > 0 else {
            return false
        }
        let screen = window.screen ?? NSScreen.main
        if let topRightArea = screen?.auxiliaryTopRightArea {
            // If the status item falls left of the right-side auxiliary menu bar area, it is hidden behind the notch.
            return window.frame.minX >= topRightArea.minX - 2
        }
        return true
    }

    private func positionTopRight(_ panel: NSPanel) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = panel.frame.size
        let origin = NSPoint(
            x: visible.maxX - size.width - 12,
            y: visible.maxY - size.height - 8
        )
        panel.setFrameOrigin(origin)
    }

    // MARK: - POSIX Signal Cleanup

    private func installSignalHandlers() {
        guard signalSources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.closeMixer()
                    self?.viewModel.stop()
                    NSApplication.shared.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func cancelSignalHandlers() {
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
    }
}

@main
@MainActor
enum MySoundAppMain {
    private static var appDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        appDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
