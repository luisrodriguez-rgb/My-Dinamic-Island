import AppKit
import Foundation
import MySoundCore
import Observation

/// Coordinates state and user actions between CoreAudio process taps and the browser WebSocket bridge.
@MainActor
@Observable
public final class MixerViewModel {
    private enum CachedAppIcon {
        case image(NSImage)
        case missing
    }

    public private(set) var apps: [AudioApp] = []
    public private(set) var tabs: [BrowserTab] = []
    public private(set) var permissionStatus: AudioPermissionStatus = .unknown
    public private(set) var bridgeState: BridgeConnectionState = .stopped
    public private(set) var safariStatus: SafariBridgeStatus = .inactive
    public private(set) var startupError: String?
    public var selectedMediaTabID: String? {
        didSet {
            guard selectedMediaTabID != oldValue else { return }
            recomputeDerivedState()
        }
    }

    public private(set) var isAnyUnmuted: Bool = false
    public private(set) var hasControllableItems: Bool = false
    public private(set) var hasActiveAudio: Bool = false
    public private(set) var hasMultipleBrowsers: Bool = false
    public private(set) var mediaTabs: [BrowserTab] = []
    public private(set) var primaryMediaTab: BrowserTab? = nil
    public private(set) var isSafariAudioRunning: Bool = false

    @ObservationIgnored private let audioController: any AudioControllerProtocol
    @ObservationIgnored private let bridgeService: any BridgeServiceProtocol
    @ObservationIgnored private var streamTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var iconCache: [String: CachedAppIcon] = [:]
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
                    self?.applyTabsUpdate(updatedTabs)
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
            recomputeDerivedState()
        }
        audioController.setVolume(forAppID: appID, gain: clamped)
    }

    /// Toggles mute state for a macOS application.
    public func toggleAppMute(appID: String) {
        guard let index = apps.firstIndex(where: { $0.id == appID }) else { return }
        let nextMuted = !apps[index].isMuted
        apps[index].isMuted = nextMuted
        recomputeDerivedState()
        audioController.setMuted(forAppID: appID, muted: nextMuted)
    }

    /// Updates gain for a browser tab, clamped to `GainLimits`.
    public func setTabVolume(tab: BrowserTab, gain: Float) {
        let clamped = GainLimits.clamp(gain)
        if let index = tabs.firstIndex(where: { $0.id == tab.id }) {
            tabs[index].gain = clamped
            recomputeDerivedState()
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
            recomputeDerivedState()
        }
        bridgeService.setTabMuted(clientId: tab.clientId, tabId: tab.tabId, muted: nextMuted)
    }

    /// Toggles play/pause for media inside a browser tab without switching tabs or Spaces.
    public func toggleTabPlayPause(tab: BrowserTab) {
        if let index = tabs.firstIndex(where: { $0.id == tab.id }),
           let currentPlaying = tabs[index].isPlaying {
            tabs[index].isPlaying = !currentPlaying
            recomputeDerivedState()
        }
        bridgeService.toggleTabPlayPause(clientId: tab.clientId, tabId: tab.tabId)
    }

    /// Seeks forward or backward inside a browser tab's active media element.
    public func seekTab(tab: BrowserTab, deltaSeconds: Double) {
        if let index = tabs.firstIndex(where: { $0.id == tab.id }),
           let current = tabs[index].currentTime {
            let maxTime = tabs[index].duration ?? GainLimits.maxMediaSeconds
            tabs[index].currentTime = GainLimits.clampMediaSeconds(min(maxTime, max(0, current + deltaSeconds)))
            recomputeDerivedState()
        }
        bridgeService.seekTab(clientId: tab.clientId, tabId: tab.tabId, deltaSeconds: deltaSeconds)
    }

    /// Brings the target browser window and tab to the foreground.
    public func focusTab(tab: BrowserTab) {
        bridgeService.focusTab(clientId: tab.clientId, tabId: tab.tabId)
    }

    /// Resets all applications and browser tabs back to unity gain (`1.0`) and unmuted.
    public func resetAll() {
        var nextApps = apps
        for index in nextApps.indices {
            nextApps[index].gain = GainLimits.unity
            nextApps[index].isMuted = false
        }
        apps = nextApps
        audioController.resetAll()

        var nextTabs = tabs
        for index in nextTabs.indices {
            nextTabs[index].gain = GainLimits.unity
            nextTabs[index].isMuted = false
        }
        tabs = nextTabs
        recomputeDerivedState()

        for tab in nextTabs {
            bridgeService.resetTab(clientId: tab.clientId, tabId: tab.tabId)
        }
    }

    /// Mutes all apps and tabs if any item is unmuted; otherwise unmutes all items.
    public func toggleMuteAll() {
        guard hasControllableItems else { return }
        let targetMuted = isAnyUnmuted

        var nextApps = apps
        for index in nextApps.indices {
            nextApps[index].isMuted = targetMuted
        }
        apps = nextApps
        for app in nextApps {
            audioController.setMuted(forAppID: app.id, muted: targetMuted)
        }

        var nextTabs = tabs
        for index in nextTabs.indices {
            nextTabs[index].isMuted = targetMuted
        }
        tabs = nextTabs
        recomputeDerivedState()
        for tab in nextTabs {
            bridgeService.setTabMuted(
                clientId: tab.clientId,
                tabId: tab.tabId,
                muted: targetMuted
            )
        }
    }

    /// Requests a fresh snapshot of macOS audio apps and browser tabs.
    public func refresh() {
        audioController.refreshApps()
        bridgeService.requestSync()
    }

    /// Requests an immediate browser bridge sync (Chrome/Safari) without forcing a CoreAudio process rescan.
    public func refreshBridge() {
        bridgeService.requestSync()
    }

    /// Clears persisted TOFU extension pinning so another Chromium extension profile can pair.
    public func resetPinnedExtensions() {
        bridgeService.resetPinnedExtensions()
    }

    /// Returns a cached application icon (downscaled to `48×48`) for the given `AudioApp`, if available.
    public func appIcon(for app: AudioApp) -> NSImage? {
        if let cached = iconCache[app.id] {
            switch cached {
            case .image(let img):
                return img
            case .missing:
                return nil
            }
        }
        guard app.pid > 0,
              let rawIcon = NSRunningApplication(processIdentifier: app.pid)?.icon else {
            iconCache[app.id] = .missing
            return nil
        }
        let smallIcon = Self.downscaleIcon(rawIcon, targetSize: 48)
        iconCache[app.id] = .image(smallIcon)
        return smallIcon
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
        recomputeDerivedState()
    }

    private func applyTabsUpdate(_ updatedTabs: [BrowserTab]) {
        tabs = updatedTabs
        if let selectedID = selectedMediaTabID,
           !updatedTabs.contains(where: { $0.id == selectedID && $0.supportsPlaybackControls }) {
            selectedMediaTabID = nil
            return
        }
        recomputeDerivedState()
    }

    private func recomputeDerivedState() {
        let controllable = !apps.isEmpty || !tabs.isEmpty
        if hasControllableItems != controllable {
            hasControllableItems = controllable
        }

        let anyUnmuted = apps.contains(where: { !$0.isMuted }) || tabs.contains(where: { !$0.isMuted })
        if isAnyUnmuted != anyUnmuted {
            isAnyUnmuted = anyUnmuted
        }

        let activeAudio = apps.contains(where: { $0.isRunningOutput && !$0.isMuted }) ||
            tabs.contains(where: { ($0.audible || $0.isPlaying == true) && !$0.isMuted })
        if hasActiveAudio != activeAudio {
            hasActiveAudio = activeAudio
        }

        let safariRunning = apps.contains(where: {
            $0.bundleIdentifier == "com.apple.Safari" && $0.isRunningOutput
        })
        if isSafariAudioRunning != safariRunning {
            isSafariAudioRunning = safariRunning
        }

        var browserNames: Set<String> = []
        var nextMediaTabs: [BrowserTab] = []
        for tab in tabs {
            browserNames.insert(tab.browserName)
            if tab.supportsPlaybackControls {
                nextMediaTabs.append(tab)
            }
        }

        let multipleBrowsers = browserNames.count > 1
        if hasMultipleBrowsers != multipleBrowsers {
            hasMultipleBrowsers = multipleBrowsers
        }

        if mediaTabs != nextMediaTabs {
            mediaTabs = nextMediaTabs
        }

        let nextPrimary: BrowserTab?
        if let selectedMediaTabID,
           let selected = nextMediaTabs.first(where: { $0.id == selectedMediaTabID }) {
            nextPrimary = selected
        } else {
            nextPrimary = nextMediaTabs.first(where: { $0.isPlaying == true }) ?? nextMediaTabs.first
        }
        if primaryMediaTab != nextPrimary {
            primaryMediaTab = nextPrimary
        }
    }

    private static func downscaleIcon(_ source: NSImage, targetSize: CGFloat) -> NSImage {
        let outSize = NSSize(width: targetSize, height: targetSize)
        return NSImage(size: outSize, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: rect, from: .zero, operation: .copy, fraction: 1.0)
            return true
        }
    }
}
