import AppKit
import AudioEngine
import Bridge
import SwiftUI
import UI

/// Application delegate managing the shared `MixerViewModel` lifecycle,
/// accessory activation policy, and deterministic CoreAudio teardown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel: MixerViewModel

    override init() {
        self.viewModel = MixerViewModel(
            audioController: CoreAudioController(),
            bridgeService: WebSocketBridgeServer()
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        viewModel.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel.stop()
    }
}

@main
struct MySoundApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("My-Sound", systemImage: "slider.horizontal.3") {
            MixerPopoverView(viewModel: appDelegate.viewModel)
        }
        .menuBarExtraStyle(.window)
    }
}
