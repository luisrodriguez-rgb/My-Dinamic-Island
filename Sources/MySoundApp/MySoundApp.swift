import AppKit
import AudioEngine
import Bridge
import Darwin
import SwiftUI
import UI

/// Application delegate managing the shared `MixerViewModel` lifecycle,
/// accessory activation policy, POSIX signal cleanup, and deterministic CoreAudio teardown on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel: MixerViewModel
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
        viewModel.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelSignalHandlers()
        viewModel.stop()
    }

    private func installSignalHandlers() {
        guard signalSources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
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
struct MySoundApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("My-Sound", systemImage: "slider.horizontal.3") {
            MixerPopoverView(viewModel: appDelegate.viewModel)
        }
        .menuBarExtraStyle(.window)
    }
}
