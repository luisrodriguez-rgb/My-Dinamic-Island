import AppKit
import AudioEngine
import Bridge
import Darwin
import UI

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
        let vm = MixerViewModel(
            audioController: CoreAudioController(),
            bridgeService: WebSocketBridgeServer()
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
            button.toolTip = "My-Sound (⌃⌥M)"
            button.target = self
            button.action = #selector(toggleIsland(_:))
        }
        self.statusItem = item
    }

    @objc
    private func toggleIsland(_ sender: AnyObject?) {
        islandController.togglePinned()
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
