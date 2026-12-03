import AppKit
import AudioEngine
import Bridge
import Darwin
import os
import UI

/// Thread-safe shared activity flag signaling `SafariTabBridge` when CoreAudio detects active Safari playback.
private final class SafariAudioActivityFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    private var safariBridge: SafariTabBridge?

    func attach(safariBridge: SafariTabBridge) {
        lock.withLock { _ in
            self.safariBridge = safariBridge
        }
    }

    var isSafariRunningOutput: Bool {
        lock.withLock { $0 }
    }

    func update(running: Bool) {
        let shouldTriggerSync: SafariTabBridge? = lock.withLock { state in
            let changed = state != running
            state = running
            return (changed && running) ? safariBridge : nil
        }
        shouldTriggerSync?.requestSync()
    }
}

/// Application delegate managing the Dynamic Island notch controller, global hotkey (`⌃⌥M`),
/// optional menu bar item, POSIX signal cleanup, and deterministic CoreAudio teardown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel: MixerViewModel
    private let islandController: NotchIslandController
    private var hotKeyManager: GlobalHotKeyManager?
    private var statusItem: NSStatusItem?
    private var signalSources: [DispatchSourceSignal] = []

    override init() {
        let safariFlag = SafariAudioActivityFlag()
        let safariBridge = SafariTabBridge(shouldPollSafari: {
            safariFlag.isSafariRunningOutput
        })
        safariFlag.attach(safariBridge: safariBridge)

        let audioController = CoreAudioController(onSafariAudioRunningChanged: { running in
            safariFlag.update(running: running)
        })

        let vm = MixerViewModel(
            audioController: audioController,
            bridgeService: CompositeBridgeService(
                websocketBridge: WebSocketBridgeServer(pinFirstExtensionOrigin: true),
                safariBridge: safariBridge
            )
        )
        self.viewModel = vm
        self.islandController = NotchIslandController(viewModel: vm)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        installSignalHandlers()
        setupStatusItem()

        let hotKey = GlobalHotKeyManager { [weak self] in
            self?.islandController.togglePinned()
        }
        hotKey.register()
        self.hotKeyManager = hotKey

        viewModel.start()
        islandController.start()

        // Expand immediately on first launch so the user sees the Dynamic Island right away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.islandController.expand(pinned: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        islandController.expand(pinned: true)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelSignalHandlers()
        hotKeyManager?.unregister()
        islandController.stop()
        viewModel.stop()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "slider.horizontal.3",
                accessibilityDescription: "My-Sound"
            )
            image?.isTemplate = true
            button.image = image
            button.toolTip = "My-Sound (clic: abrir/cerrar · clic derecho: menú · ⌃⌥M)"
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = item
    }

    @objc
    private func handleStatusItemClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)

        if isRightClick, let item = statusItem, let button = item.button {
            let menu = NSMenu()
            menu.addItem(
                withTitle: "Abrir / Ocultar Isla (⌃⌥M)",
                action: #selector(toggleIslandFromMenu(_:)),
                keyEquivalent: ""
            )
            let resetItem = NSMenuItem(
                title: "Restablecer todo al 100%",
                action: #selector(resetAllFromMenu(_:)),
                keyEquivalent: ""
            )
            resetItem.isEnabled = viewModel.hasControllableItems
            menu.addItem(resetItem)
            menu.addItem(.separator())
            menu.addItem(
                withTitle: "Salir de My-Sound",
                action: #selector(quitFromMenu(_:)),
                keyEquivalent: "q"
            )
            for menuItem in menu.items {
                menuItem.target = self
            }
            item.menu = menu
            button.performClick(nil)
            item.menu = nil
        } else {
            islandController.togglePinned()
        }
    }

    @objc
    private func toggleIslandFromMenu(_ sender: AnyObject?) {
        islandController.togglePinned()
    }

    @objc
    private func resetAllFromMenu(_ sender: AnyObject?) {
        viewModel.resetAll()
    }

    @objc
    private func quitFromMenu(_ sender: AnyObject?) {
        NSApplication.shared.terminate(nil)
    }

    private func installSignalHandlers() {
        guard signalSources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.islandController.stop()
                    self?.hotKeyManager?.unregister()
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
