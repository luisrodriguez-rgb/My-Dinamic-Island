import AppKit
import Foundation
import MySoundCore
import Observation

/// Coordinates state and user actions between CoreAudio process taps and the browser WebSocket bridge.
@MainActor
@Observable
public final class MixerViewModel {
    public private(set) var apps: [AudioApp] = []
    public private(set) var tabs: [BrowserTab] = []
    public private(set) var permissionStatus: AudioPermissionStatus = .unknown
    public private(set) var bridgeState: BridgeConnectionState = .stopped
    public private(set) var safariStatus: SafariBridgeStatus = .inactive
    public private(set) var startupError: String?
    public var selectedMediaTabID: String?

    @ObservationIgnored private let audioController: any AudioControllerProtocol
    @ObservationIgnored private let bridgeService: any BridgeServiceProtocol
    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]
    @ObservationIgnored private var isStarted = false

    private static let audioCaptureSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
    )
    private static let screenCaptureFallbackURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )
    private static let automationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    )

    public init(
        audioController: any AudioControllerProtocol,
        bridgeService: any BridgeServiceProtocol
    ) {
        self.audioController = audioController
        self.bridgeService = bridgeService
    }

    /// True when at least one app or tab is currently unmuted.
    public var isAnyUnmuted: Bool {
        apps.contains(where: { !$0.isMuted }) || tabs.contains(where: { !$0.isMuted })
    }

    /// True when there is at least one app or tab available to control.
    public var hasControllableItems: Bool {
        !apps.isEmpty || !tabs.isEmpty
    }

    /// True when any active application or media tab is currently producing unmuted audio.
    public var hasActiveAudio: Bool {
        apps.contains(where: { $0.isRunningOutput && !$0.isMuted }) ||
        tabs.contains(where: { ($0.audible || $0.isPlaying == true) && !$0.isMuted })
    }

    /// True when tabs from more than one Chromium browser are connected simultaneously.
    public var hasMultipleBrowsers: Bool {
        Set(tabs.map(\.browserName)).count > 1
    }

    /// All browser tabs that expose a controllable media player (excludes calls/notification pings).
    public var mediaTabs: [BrowserTab] {
        tabs.filter(\.supportsPlaybackControls)
    }

    /// Primary browser media tab highlighted in the Dynamic Island Now Playing strip.
    public var primaryMediaTab: BrowserTab? {
        let eligible = mediaTabs
        if let selectedMediaTabID,
           let selected = eligible.first(where: { $0.id == selectedMediaTabID }) {
            return selected
        }
        return eligible.first(where: { $0.isPlaying == true }) ?? eligible.first
    }

    /// Pins a specific controllable media tab into the Dynamic Island hero strip.
    public func selectMediaTab(_ tab: BrowserTab) {
        guard tab.supportsPlaybackControls else { return }
        selectedMediaTabID = tab.id
    }

    /// Cycles the highlighted media tab in the Dynamic Island hero strip when multiple media tabs exist.
    public func cycleMediaTab(offset: Int) {
        let eligible = mediaTabs
        guard eligible.count > 1 else { return }
        let currentIndex = primaryMediaTab.flatMap { current in
            eligible.firstIndex(where: { $0.id == current.id })
        } ?? 0
        let count = eligible.count
        let nextIndex = ((currentIndex + offset) % count + count) % count
        selectedMediaTabID = eligible[nextIndex].id
    }

    /// Returns the icon of the primary active macOS application (for compact Dynamic Island display).
    public var primaryActiveAppIcon: NSImage? {
        if let active = apps.first(where: { $0.isRunningOutput && !$0.isMuted }) {
            return appIcon(for: active)
        }
        if let first = apps.first {
            return appIcon(for: first)
        }
        return nil
    }

    /// Starts both audio and bridge services and begins consuming their update streams.
    /// Calling `start()` while already started is a no-op.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        startupError = nil

        let appStream = audioController.appUpdates()
        let permissionStream = audioController.permissionStatusUpdates()
        let tabStream = bridgeService.tabUpdates()
        let connectionStream = bridgeService.connectionStateUpdates()
        let safariStream = bridgeService.safariStatusUpdates()

        var errors: [String] = []
        do {
            try audioController.start()
        } catch {
            errors.append("AudioEngine: \(error.localizedDescription)")
        }

        do {
            try bridgeService.start()
        } catch {
            errors.append("Bridge: \(error.localizedDescription)")
        }

        if !errors.isEmpty {
            startupError = errors.joined(separator: "\n")
        }

        streamTasks = [
            Task { [weak self] in
                for await updatedApps in appStream {
                    guard !Task.isCancelled else { break }
                    self?.applyAppUpdate(updatedApps)
                }
            },
            Task { [weak self] in
                for await status in permissionStream {
                    guard !Task.isCancelled else { break }
                    self?.permissionStatus = status
                }
            },
            Task { [weak self] in
                for await updatedTabs in tabStream {
                    guard !Task.isCancelled else { break }
                    self?.tabs = updatedTabs
                    if let selectedID = self?.selectedMediaTabID,
                       !updatedTabs.contains(where: { $0.id == selectedID && $0.supportsPlaybackControls }) {
                        self?.selectedMediaTabID = nil
                    }
                }
            },
            Task { [weak self] in
                for await state in connectionStream {
                    guard !Task.isCancelled else { break }
                    self?.bridgeState = state
                }
            },
            Task { [weak self] in
                for await sStatus in safariStream {
                    guard !Task.isCancelled else { break }
                    self?.safariStatus = sStatus
                }
            }
        ]
    }

    /// Cancels all stream consumer tasks and stops both underlying services.
    public func stop() {
        guard isStarted else { return }
        isStarted = false

        for task in streamTasks {
            task.cancel()
        }
        streamTasks.removeAll()

        audioController.stop()
        bridgeService.stop()
    }

    /// Updates gain for a macOS application, clamped to `GainLimits`.
    public func setAppVolume(appID: String, gain: Float) {
        let clamped = GainLimits.clamp(gain)
        if let index = apps.firstIndex(where: { $0.id == appID }) {
            apps[index].gain = clamped
        }
        audioController.setVolume(forAppID: appID, gain: clamped)
    }

    /// Toggles mute state for a macOS application.
    public func toggleAppMute(appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        let nextMuted = !apps[index].isMuted
        apps[index].isMuted = nextMuted
        audioController.setMuted(forAppID: appID, muted: nextMuted)
    }

    /// Updates gain for a browser tab, clamped to `GainLimits`.
    public func setTabVolume(tab: BrowserTab, gain: Float) {
        let clamped = GainLimits.clamp(gain)
        if let index = tabs.firstIndex(where: { $0.id == tab.id }) {
            tabs[index].gain = clamped
        }
        bridgeService.setTabVolume(clientId: tab.clientId, tabId: tab.tabId, gain: clamped)
    }

    /// Toggles mute state for a browser tab.
    public func toggleTabMute(tab: BrowserTab) {
        let index = tabs.firstIndex(where: { $0.id == tab.id })
        let currentMuted = index.map { tabs[$0].isMuted } ?? tab.isMuted
        let nextMuted = !currentMuted
        if let index {
            tabs[index].isMuted = nextMuted
        }
        bridgeService.setTabMuted(clientId: tab.clientId, tabId: tab.tabId, muted: nextMuted)
    }

    /// Toggles play/pause for media inside a browser tab without switching tabs or Spaces.
    public func toggleTabPlayPause(tab: BrowserTab) {
        if let index = tabs.firstIndex(where: { $0.id == tab.id }),
           let currentPlaying = tabs[index].isPlaying {
            tabs[index].isPlaying = !currentPlaying
        }
        bridgeService.toggleTabPlayPause(clientId: tab.clientId, tabId: tab.tabId)
    }

    /// Seeks forward or backward inside a browser tab's active media element.
    public func seekTab(tab: BrowserTab, deltaSeconds: Double) {
        if let index = tabs.firstIndex(where: { $0.id == tab.id }),
           let current = tabs[index].currentTime {
            let maxTime = tabs[index].duration ?? GainLimits.maxMediaSeconds
            tabs[index].currentTime = GainLimits.clampMediaSeconds(min(maxTime, max(0, current + deltaSeconds)))
        }
        bridgeService.seekTab(clientId: tab.clientId, tabId: tab.tabId, deltaSeconds: deltaSeconds)
    }

    /// Brings the target browser window and tab to the foreground.
    public func focusTab(tab: BrowserTab) {
        bridgeService.focusTab(clientId: tab.clientId, tabId: tab.tabId)
    }

    /// Resets all applications and browser tabs back to unity gain (`1.0`) and unmuted.
    public func resetAll() {
        for index in apps.indices {
            apps[index].gain = GainLimits.unity
            apps[index].isMuted = false
        }
        audioController.resetAll()

        let currentTabs = tabs
        for index in tabs.indices {
            tabs[index].gain = GainLimits.unity
            tabs[index].isMuted = false
        }
        for tab in currentTabs {
            bridgeService.resetTab(clientId: tab.clientId, tabId: tab.tabId)
        }
    }

    /// Mutes all apps and tabs if any item is unmuted; otherwise unmutes all items.
    public func toggleMuteAll() {
        guard hasControllableItems else { return }
        let targetMuted = isAnyUnmuted

        for index in apps.indices {
            apps[index].isMuted = targetMuted
            audioController.setMuted(forAppID: apps[index].id, muted: targetMuted)
        }

        for index in tabs.indices {
            tabs[index].isMuted = targetMuted
            bridgeService.setTabMuted(
                clientId: tabs[index].clientId,
                tabId: tabs[index].tabId,
                muted: targetMuted
            )
        }
    }

    /// Requests a fresh snapshot of macOS audio apps and browser tabs.
    public func refresh() {
        audioController.refreshApps()
        bridgeService.requestSync()
    }

    /// Returns a cached application icon for the given `AudioApp`, if available.
    public func appIcon(for app: AudioApp) -> NSImage? {
        if let cached = iconCache[app.id] {
            return cached
        }
        guard app.pid > 0,
              let icon = NSRunningApplication(processIdentifier: app.pid)?.icon else {
            return nil
        }
        iconCache[app.id] = icon
        return icon
    }

    /// Opens macOS System Settings directly to the Audio Capture privacy pane,
    /// falling back to Screen & System Audio Recording if unavailable.
    public func openSystemAudioPermissions() {
        if let url = Self.audioCaptureSettingsURL, NSWorkspace.shared.open(url) {
            return
        }
        if let fallbackURL = Self.screenCaptureFallbackURL {
            _ = NSWorkspace.shared.open(fallbackURL)
        }
    }

    /// Opens macOS System Settings directly to the Automation privacy pane (Safari Apple Events).
    public func openAutomationPermissions() {
        if let url = Self.automationSettingsURL {
            _ = NSWorkspace.shared.open(url)
        }
    }

    private func applyAppUpdate(_ updatedApps: [AudioApp]) {
        apps = updatedApps
        let activeIDs = Set(updatedApps.map(\.id))
        iconCache = iconCache.filter { activeIDs.contains($0.key) }
    }
}
