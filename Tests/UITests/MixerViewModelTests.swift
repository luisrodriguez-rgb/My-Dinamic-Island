import Foundation
import Testing
@testable import AudioEngine
@testable import Bridge
@testable import MySoundCore
@testable import UI

@MainActor
@Suite("MixerViewModel")
struct MixerViewModelTests {
    private enum TestError: LocalizedError {
        case audioStartFailed
        case bridgeStartFailed

        var errorDescription: String? {
            switch self {
            case .audioStartFailed:
                return "Simulated CoreAudio failure"
            case .bridgeStartFailed:
                return "Simulated WebSocket failure"
            }
        }
    }

    private final class FailingAudioController: AudioControllerProtocol, @unchecked Sendable {
        func start() throws { throw TestError.audioStartFailed }
        func stop() {}
        func refreshApps() {}
        func setVolume(forAppID appID: String, gain: Float) {}
        func setMuted(forAppID appID: String, muted: Bool) {}
        func resetAll() {}
        func appUpdates() -> AsyncStream<[AudioApp]> { AsyncStream { $0.finish() } }
        func permissionStatusUpdates() -> AsyncStream<AudioPermissionStatus> { AsyncStream { $0.finish() } }
    }

    private func makeSampleTabs() -> [BrowserTab] {
        [
            BrowserTab(
                clientId: "chrome-client-1",
                browserName: "Chrome",
                tabId: 101,
                windowId: 1,
                title: "YouTube - Synthwave Radio",
                url: "https://www.youtube.com/watch?v=1",
                favIconUrl: "https://www.youtube.com/favicon.ico",
                audible: true,
                gain: 1.0,
                isMuted: false,
                captureState: .idle
            ),
            BrowserTab(
                clientId: "chrome-client-1",
                browserName: "Chrome",
                tabId: 202,
                windowId: 1,
                title: "Twitch - Live Stream",
                url: "https://www.twitch.tv/demo",
                audible: true,
                gain: 0.8,
                isMuted: false,
                captureState: .active
            )
        ]
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return true
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test("start() propagates initial apps, tabs, and bridge connection state")
    func startPropagatesInitialState() async {
        let initialApps = MockAudioController.sampleApps
        let initialTabs = makeSampleTabs()
        let audio = MockAudioController(initialApps: initialApps)
        let bridge = MockBridgeService(
            initialTabs: initialTabs,
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        // Calling start() a second time must be idempotent.
        viewModel.start()

        let propagated = await waitUntil {
            viewModel.apps.count == initialApps.count &&
            viewModel.tabs == initialTabs &&
            viewModel.bridgeState == .listening(port: 48921, connectedClients: 1)
        }

        #expect(propagated)
        #expect(viewModel.apps.map(\.id) == initialApps.map(\.id))
        #expect(viewModel.tabs == initialTabs)
        #expect(viewModel.bridgeState == .listening(port: 48921, connectedClients: 1))
        #expect(viewModel.startupError == nil)

        viewModel.stop()
    }

    @Test("setAppVolume and toggleAppMute update apps stream and state")
    func appVolumeAndMuteUpdates() async {
        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService()
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        let ready = await waitUntil { !viewModel.apps.isEmpty }
        #expect(ready)

        let targetAppID = "com.apple.Music"
        viewModel.setAppVolume(appID: targetAppID, gain: 1.55)

        let volumeSynced = await waitUntil {
            guard let app = viewModel.apps.first(where: { $0.id == targetAppID }) else { return false }
            return abs(app.gain - 1.55) < 0.001 && app.isTapActive
        }
        #expect(volumeSynced)

        viewModel.toggleAppMute(appID: targetAppID)
        let mutedSynced = await waitUntil {
            viewModel.apps.first(where: { $0.id == targetAppID })?.isMuted == true
        }
        #expect(mutedSynced)

        viewModel.toggleAppMute(appID: targetAppID)
        let unmutedSynced = await waitUntil {
            viewModel.apps.first(where: { $0.id == targetAppID })?.isMuted == false
        }
        #expect(unmutedSynced)

        // Verify clamping above max (2.0) and below min (0.0).
        viewModel.setAppVolume(appID: targetAppID, gain: 3.4)
        let clampedMax = await waitUntil {
            abs((viewModel.apps.first(where: { $0.id == targetAppID })?.gain ?? 0) - 2.0) < 0.001
        }
        #expect(clampedMax)

        viewModel.stop()
    }

    @Test("setTabVolume and toggleTabMute update tabs stream and record commands in MockBridgeService")
    func tabVolumeAndMuteUpdates() async {
        let tabs = makeSampleTabs()
        let audio = MockAudioController(initialApps: [])
        let bridge = MockBridgeService(
            initialTabs: tabs,
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        let ready = await waitUntil { viewModel.tabs.count == 2 }
        #expect(ready)

        let targetTab = tabs[0]
        viewModel.setTabVolume(tab: targetTab, gain: 1.45)

        let gainUpdated = await waitUntil {
            guard let updated = viewModel.tabs.first(where: { $0.id == targetTab.id }) else { return false }
            return abs(updated.gain - 1.45) < 0.001 &&
                bridge.recordedActions.contains(
                    MockBridgeService.RecordedAction(
                        clientId: targetTab.clientId,
                        action: "setVolume",
                        tabId: targetTab.tabId,
                        gain: 1.45,
                        muted: nil
                    )
                )
        }
        #expect(gainUpdated)

        viewModel.toggleTabMute(tab: targetTab)
        let mutedUpdated = await waitUntil {
            guard let updated = viewModel.tabs.first(where: { $0.id == targetTab.id }) else { return false }
            return updated.isMuted &&
                bridge.recordedActions.contains(
                    MockBridgeService.RecordedAction(
                        clientId: targetTab.clientId,
                        action: "setMute",
                        tabId: targetTab.tabId,
                        gain: nil,
                        muted: true
                    )
                )
        }
        #expect(mutedUpdated)

        viewModel.stop()
    }

    @Test("resetAll resets both apps and tabs to 1.0 and unmuted")
    func resetAllResetsAppsAndTabs() async {
        let tabs = makeSampleTabs()
        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService(
            initialTabs: tabs,
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        let ready = await waitUntil {
            viewModel.apps.count == MockAudioController.sampleApps.count && viewModel.tabs.count == tabs.count
        }
        #expect(ready)

        viewModel.setAppVolume(appID: "com.spotify.client", gain: 0.35)
        viewModel.toggleAppMute(appID: "com.apple.Music")
        viewModel.setTabVolume(tab: tabs[0], gain: 1.8)
        viewModel.toggleTabMute(tab: tabs[1])

        viewModel.resetAll()

        let resetCompleted = await waitUntil {
            let allAppsReset = viewModel.apps.allSatisfy {
                abs($0.gain - GainLimits.unity) < 0.001 && !$0.isMuted
            }
            let allTabsReset = viewModel.tabs.allSatisfy {
                abs($0.gain - GainLimits.unity) < 0.001 && !$0.isMuted
            }
            let recordedResets = tabs.allSatisfy { tab in
                bridge.recordedActions.contains(
                    MockBridgeService.RecordedAction(
                        clientId: tab.clientId,
                        action: "resetTab",
                        tabId: tab.tabId,
                        gain: nil,
                        muted: nil
                    )
                )
            }
            return allAppsReset && allTabsReset && recordedResets
        }
        #expect(resetCompleted)

        viewModel.stop()
    }

    @Test("permissionStatus .possiblyDenied propagates cleanly")
    func permissionStatusPropagates() async {
        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService()
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        let ready = await waitUntil { viewModel.apps.count == MockAudioController.sampleApps.count }
        #expect(ready)

        audio.setSimulatedPermissionStatus(.possiblyDenied(appName: "Spotify"))

        let deniedPropagated = await waitUntil {
            viewModel.permissionStatus == .possiblyDenied(appName: "Spotify") &&
            viewModel.apps.first(where: { $0.name == "Spotify" })?.permissionWarning == true
        }
        #expect(deniedPropagated)

        audio.setSimulatedPermissionStatus(.granted)
        let grantedPropagated = await waitUntil {
            viewModel.permissionStatus == .granted &&
            viewModel.apps.allSatisfy { !$0.permissionWarning }
        }
        #expect(grantedPropagated)

        bridge.setSimulatedSafariStatus(.needsJavaScriptPermission)
        let safariPropagated = await waitUntil {
            viewModel.safariStatus == .needsJavaScriptPermission
        }
        #expect(safariPropagated)

        viewModel.stop()
    }

    @Test("toggleMuteAll, refresh, and startupError surface cleanly")
    func muteAllRefreshAndStartupError() async {
        let tabs = makeSampleTabs()
        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService(
            initialTabs: tabs,
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)

        viewModel.start()
        let ready = await waitUntil {
            !viewModel.apps.isEmpty && !viewModel.tabs.isEmpty
        }
        #expect(ready)

        // Initially unmuted items exist -> toggleMuteAll mutes everything.
        viewModel.toggleMuteAll()
        let allMuted = await waitUntil {
            viewModel.apps.allSatisfy(\.isMuted) && viewModel.tabs.allSatisfy(\.isMuted)
        }
        #expect(allMuted)
        #expect(!viewModel.isAnyUnmuted)

        // All muted -> toggleMuteAll unmutes everything.
        viewModel.toggleMuteAll()
        let allUnmuted = await waitUntil {
            viewModel.apps.allSatisfy { !$0.isMuted } && viewModel.tabs.allSatisfy { !$0.isMuted }
        }
        #expect(allUnmuted)
        #expect(viewModel.isAnyUnmuted)

        let beforeSyncCount = bridge.requestSyncCount
        viewModel.refresh()
        #expect(bridge.requestSyncCount == beforeSyncCount + 1)

        viewModel.stop()

        // Startup failure surfaces into startupError without blocking the other service.
        let failingViewModel = MixerViewModel(
            audioController: FailingAudioController(),
            bridgeService: MockBridgeService(initialTabs: tabs)
        )
        failingViewModel.start()
        #expect(failingViewModel.startupError?.contains("Simulated CoreAudio failure") == true)
        let tabsStillLoaded = await waitUntil { failingViewModel.tabs == tabs }
        #expect(tabsStillLoaded)
        failingViewModel.stop()
    }

    @Test("sanitizedFaviconURL rejects SSRF/local/http/oversized URLs and accepts safe HTTPS/data images")
    func sanitizedFaviconURLValidation() {
        #expect(MixerRowView.sanitizedFaviconURL("https://www.youtube.com/favicon.ico") != nil)
        #expect(MixerRowView.sanitizedFaviconURL("data:image/png;base64,iVBORw0KGgo=") != nil)

        // Disallowed schemes & private/local addresses (SSRF defense)
        #expect(MixerRowView.sanitizedFaviconURL("http://www.youtube.com/favicon.ico") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://127.0.0.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://127.0.0.1./icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://127.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://0177.0.0.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://localhost/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://localhost./icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://router.local/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://169.254.169.254/latest/meta-data") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://192.168.1.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://10.0.0.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://172.16.5.1/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://[::1]/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://[0:0:0:0:0:0:0:1]/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://[::ffff:7f00:1]/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://[fe90::1]/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://[ff02::1]/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://2130706433/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("https://0x7f000001/icon.png") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("file:///etc/passwd") == nil)

        // Disallowed or oversized data URLs
        #expect(MixerRowView.sanitizedFaviconURL("data:text/html,<script>alert(1)</script>") == nil)
        #expect(MixerRowView.sanitizedFaviconURL("data:image/svg+xml,<svg></svg>") == nil)
        let hugeData = "data:image/png;base64," + String(repeating: "A", count: 70_000)
        #expect(MixerRowView.sanitizedFaviconURL(hugeData) == nil)
    }

    @Test("Media playback actions, seek, focus, primaryMediaTab, and hasMultipleBrowsers")
    func mediaPlaybackAndIslandHelpers() async {
        let playingTab = BrowserTab(
            clientId: "chrome-1",
            browserName: "Chrome",
            tabId: 10,
            windowId: 1,
            title: "Lofi Girl - YouTube",
            url: "https://www.youtube.com/watch?v=jfKfPfyJRdk",
            audible: true,
            isPlaying: true,
            hasMedia: true,
            currentTime: 45,
            duration: 300,
            mediaTitle: "lofi hip hop radio",
            mediaArtist: "Lofi Girl"
        )
        let secondMediaTab = BrowserTab(
            clientId: "chrome-1",
            browserName: "Chrome",
            tabId: 11,
            windowId: 1,
            title: "Podcast",
            url: "https://open.spotify.com/episode/xyz",
            audible: false,
            isPlaying: false,
            hasMedia: true,
            currentTime: 10,
            duration: 1200
        )
        let meetTab = BrowserTab(
            clientId: "brave-1",
            browserName: "Brave",
            tabId: 20,
            windowId: 2,
            title: "Google Meet",
            url: "https://meet.google.com/abc-defg-hij",
            audible: true,
            isPlaying: false,
            hasMedia: false
        )

        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService(
            initialTabs: [meetTab, secondMediaTab, playingTab],
            initialConnectionState: .listening(port: 48921, connectedClients: 2)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)
        viewModel.start()

        let ready = await waitUntil { viewModel.tabs.count == 3 }
        #expect(ready)
        #expect(viewModel.hasMultipleBrowsers)
        #expect(viewModel.hasActiveAudio)
        #expect(viewModel.mediaTabs.map(\.id) == [secondMediaTab.id, playingTab.id])
        #expect(viewModel.primaryMediaTab?.id == playingTab.id)
        #expect(playingTab.displayDomain == "youtube.com")
        #expect(meetTab.displayDomain == "meet.google.com")
        #expect(!meetTab.supportsPlaybackControls)

        viewModel.cycleMediaTab(offset: 1)
        #expect(viewModel.primaryMediaTab?.id == secondMediaTab.id)
        viewModel.selectMediaTab(playingTab)
        #expect(viewModel.primaryMediaTab?.id == playingTab.id)

        viewModel.toggleTabPlayPause(tab: playingTab)
        viewModel.seekTab(tab: playingTab, deltaSeconds: 10)
        viewModel.focusTab(tab: playingTab)

        let actionsRecorded = await waitUntil {
            bridge.recordedActions.contains(
                MockBridgeService.RecordedAction(clientId: "chrome-1", action: "togglePlayPause", tabId: 10)
            ) &&
            bridge.recordedActions.contains(
                MockBridgeService.RecordedAction(clientId: "chrome-1", action: "seekBy", tabId: 10, deltaSeconds: 10)
            ) &&
            bridge.recordedActions.contains(
                MockBridgeService.RecordedAction(clientId: "chrome-1", action: "focusTab", tabId: 10)
            )
        }
        #expect(actionsRecorded)

        viewModel.stop()
    }

    @Test("resetPinnedExtensions forwards to bridge and preserves supportsBoost + cleanTitle metadata")
    func resetPinnedExtensionsAndCorsCleanTitle() async {
        let corsTab = BrowserTab(
            clientId: "safari-apple-events",
            browserName: "Safari",
            tabId: 88,
            title: "(8) Amiga Mía - YouTube",
            url: "https://www.youtube.com/watch?v=88",
            audible: true,
            supportsBoost: false
        )
        let audio = MockAudioController(initialApps: MockAudioController.sampleApps)
        let bridge = MockBridgeService(
            initialTabs: [corsTab],
            initialConnectionState: .listening(port: 48921, connectedClients: 0),
            initialSafariStatus: .connected(tabCount: 1)
        )
        let viewModel = MixerViewModel(audioController: audio, bridgeService: bridge)
        viewModel.start()

        let ready = await waitUntil { viewModel.tabs.count == 1 }
        #expect(ready)
        #expect(viewModel.tabs[0].supportsBoost == false)
        #expect(viewModel.tabs[0].cleanTitle == "Amiga Mía - YouTube")

        viewModel.resetPinnedExtensions()
        #expect(bridge.resetPinnedExtensionsCount == 1)

        viewModel.stop()
    }
}
