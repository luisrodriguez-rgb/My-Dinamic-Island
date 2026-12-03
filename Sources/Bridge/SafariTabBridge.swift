import AppKit
import Darwin
import Foundation
import MySoundCore
import os

public struct SafariScriptResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Native per-tab audio and media bridge for Apple Safari using JXA (`osascript -l JavaScript`).
///
/// Discovers all audible or user-adjusted tabs across Safari windows independently, allowing
/// `0%–200%` per-tab volume control (with Web Audio Boost when CORS-safe), mute, Play/Pause,
/// `±10s` seek, and tab focusing without needing a Safari Web Extension bundle.
public final class SafariTabBridge: BridgeServiceProtocol, @unchecked Sendable {
    public static let clientId = "safari-native"
    public static let browserName = "Safari"

    private static let logger = Logger(subsystem: "com.mysound.app", category: "SafariBridge")
    private static let safariBundleIdentifier = "com.apple.Safari"
    private static let normalPollInterval: TimeInterval = 3.5
    private static let backoffPollInterval: TimeInterval = 8.0
    private static let scriptTimeoutSeconds: TimeInterval = 3.0
    private static let maxOutputBytes = 512 * 1024
    private static let pollPayloadJSON = #"{"action":"poll"}"#
    private static let jxaScriptData = Data(jxaScript.utf8)
    internal static var embeddedJxaScriptForTesting: String { jxaScript }

    private struct CommandPayload: Codable {
        let action: String
        let tabId: Int?
        let windowId: Int?
        let tabIndex: Int?
        let gain: Float?
        let muted: Bool?
        let deltaSeconds: Double?
    }

    private struct JXAWireTab: Codable {
        let tabId: Int
        let windowId: Int?
        let tabIndex: Int?
        let title: String
        let url: String?
        let favIconUrl: String?
        let audible: Bool
        let gain: Float
        let muted: Bool
        let captureState: String
        let errorMessage: String?
        let isPlaying: Bool?
        let hasMedia: Bool?
        let currentTime: Double?
        let duration: Double?
        let mediaTitle: String?
        let mediaArtist: String?
        let artworkUrl: String?
        let supportsBoost: Bool?
    }

    private struct JXAResponse: Codable {
        let status: String
        let tabs: [JXAWireTab]?
        let tab: JXAWireTab?
        let removedTabId: Int?
        let errorDetail: String?
    }

    private struct TabLocation: Sendable {
        let windowId: Int
        let tabIndex: Int
    }

    private let queue = DispatchQueue(label: "com.mysound.bridge.safari")
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = NSLock()
    private let tabBroadcaster = StreamBroadcaster<[BrowserTab]>(initialValue: [])
    private let connectionBroadcaster = StreamBroadcaster<BridgeConnectionState>(initialValue: .stopped)
    private let safariStatusBroadcaster = StreamBroadcaster<SafariBridgeStatus>(initialValue: .inactive)

    private let isSafariRunningCheck: @Sendable () -> Bool
    private let shouldPollSafariCheck: @Sendable () -> Bool
    private let scriptRunner: @Sendable (_ script: String, _ payloadJSON: String) -> SafariScriptResult

    private var isStarted = false
    private var pollTimer: DispatchSourceTimer?
    private var currentStatus: SafariBridgeStatus = .inactive
    private var cachedTabs: [BrowserTab] = []
    private var locationByTabId: [Int: TabLocation] = [:]
    private var pendingVolumeByTab: [Int: (gain: Float, muted: Bool?)] = [:]
    private var lastCommandTimeByTab: [Int: ContinuousClock.Instant] = [:]
    private var volumeFlushScheduled = false

    public init(
        isSafariRunning: (@Sendable () -> Bool)? = nil,
        shouldPollSafari: (@Sendable () -> Bool)? = nil,
        scriptRunner: (@Sendable (_ script: String, _ payloadJSON: String) -> SafariScriptResult)? = nil
    ) {
        self.isSafariRunningCheck = isSafariRunning ?? {
            !NSRunningApplication.runningApplications(withBundleIdentifier: SafariTabBridge.safariBundleIdentifier).isEmpty
        }
        self.shouldPollSafariCheck = shouldPollSafari ?? { true }
        self.scriptRunner = scriptRunner ?? { script, payloadJSON in
            SafariTabBridge.runOsascript(script: script, payloadJSON: payloadJSON)
        }
    }

    deinit {
        stop()
        tabBroadcaster.finishAll()
        connectionBroadcaster.finishAll()
        safariStatusBroadcaster.finishAll()
    }

    public func start() throws {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        connectionBroadcaster.send(.listening(port: 0, connectedClients: 0))
        queue.async { [weak self] in
            self?.performPollAndScheduleNext(force: true)
        }
    }

    public func stop() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        isStarted = false
        pendingVolumeByTab.removeAll()
        lastCommandTimeByTab.removeAll()
        volumeFlushScheduled = false
        cachedTabs = []
        locationByTabId.removeAll()
        currentStatus = .inactive
        lock.unlock()

        queue.async { [weak self] in
            self?.pollTimer?.cancel()
            self?.pollTimer = nil
        }
        tabBroadcaster.send([])
        safariStatusBroadcaster.sendIfChanged(.inactive)
        connectionBroadcaster.send(.stopped)
    }

    public func setTabVolume(clientId: String, tabId: Int, gain: Float) {
        guard clientId == Self.clientId else { return }
        let clampedGain = GainLimits.clamp(gain)

        var effectiveGain = clampedGain
        var resolvedMute: Bool?
        mutateCachedTab(tabId: tabId) { tab in
            effectiveGain = tab.supportsBoost ? clampedGain : min(GainLimits.unity, clampedGain)
            tab.gain = effectiveGain
            resolvedMute = tab.isMuted
        }

        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        pendingVolumeByTab[tabId] = (gain: effectiveGain, muted: resolvedMute)
        lastCommandTimeByTab[tabId] = .now
        let shouldSchedule = !volumeFlushScheduled
        volumeFlushScheduled = true
        lock.unlock()

        if shouldSchedule {
            queue.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                self?.flushPendingVolumes()
            }
        }
    }

    public func setTabMuted(clientId: String, tabId: Int, muted: Bool) {
        guard clientId == Self.clientId else { return }
        mutateCachedTab(tabId: tabId) { tab in
            tab.isMuted = muted
        }
        lock.lock()
        lastCommandTimeByTab[tabId] = .now
        if let pending = pendingVolumeByTab[tabId] {
            pendingVolumeByTab[tabId] = (gain: pending.gain, muted: muted)
        }
        lock.unlock()
        enqueueAction("setMute", tabId: tabId, gain: cachedGain(for: tabId), muted: muted, deltaSeconds: nil)
    }

    public func resetTab(clientId: String, tabId: Int) {
        guard clientId == Self.clientId else { return }
        lock.lock()
        pendingVolumeByTab.removeValue(forKey: tabId)
        lastCommandTimeByTab[tabId] = .now
        lock.unlock()
        mutateCachedTab(tabId: tabId) { tab in
            tab.gain = GainLimits.unity
            tab.isMuted = false
            tab.captureState = .idle
            tab.errorMessage = nil
        }
        enqueueAction("resetTab", tabId: tabId, gain: GainLimits.unity, muted: false, deltaSeconds: nil)
    }

    public func toggleTabPlayPause(clientId: String, tabId: Int) {
        guard clientId == Self.clientId else { return }
        lock.lock()
        lastCommandTimeByTab[tabId] = .now
        lock.unlock()
        mutateCachedTab(tabId: tabId) { tab in
            tab.isPlaying = !(tab.isPlaying ?? true)
        }
        enqueueAction("togglePlayPause", tabId: tabId, gain: nil, muted: nil, deltaSeconds: nil)
    }

    public func seekTab(clientId: String, tabId: Int, deltaSeconds: Double) {
        guard clientId == Self.clientId else { return }
        let clampedDelta = ServerMessage.clampedSeekDelta(deltaSeconds)
        lock.lock()
        lastCommandTimeByTab[tabId] = .now
        lock.unlock()
        mutateCachedTab(tabId: tabId) { tab in
            if let current = tab.currentTime {
                let maxTime = tab.duration ?? GainLimits.maxMediaSeconds
                tab.currentTime = GainLimits.clampMediaSeconds(min(maxTime, max(0, current + clampedDelta)))
            }
        }
        enqueueAction("seekBy", tabId: tabId, gain: nil, muted: nil, deltaSeconds: clampedDelta)
    }

    public func focusTab(clientId: String, tabId: Int) {
        guard clientId == Self.clientId else { return }
        enqueueAction("focusTab", tabId: tabId, gain: nil, muted: nil, deltaSeconds: nil)
    }

    public func requestSync() {
        queue.async { [weak self] in
            self?.performPollOnce(force: true)
        }
    }

    internal func triggerScheduledPollForTesting() {
        queue.sync {
            performPollOnce(force: false)
        }
    }

    public func tabUpdates() -> AsyncStream<[BrowserTab]> {
        tabBroadcaster.stream()
    }

    public func connectionStateUpdates() -> AsyncStream<BridgeConnectionState> {
        connectionBroadcaster.stream()
    }

    public func safariStatusUpdates() -> AsyncStream<SafariBridgeStatus> {
        safariStatusBroadcaster.stream()
    }

    // MARK: - Polling & Queue Execution

    private func performPollAndScheduleNext(force: Bool = false) {
        performPollOnce(force: force)
        scheduleNextPollTimer()
    }

    private func scheduleNextPollTimer() {
        lock.lock()
        let active = isStarted
        let status = currentStatus
        lock.unlock()
        guard active else { return }

        pollTimer?.cancel()
        let interval: TimeInterval = switch status {
        case .needsJavaScriptPermission, .needsAutomationPermission:
            Self.backoffPollInterval
        case .inactive, .connected:
            Self.normalPollInterval
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: .never)
        timer.setEventHandler { [weak self] in
            self?.performPollAndScheduleNext(force: false)
        }
        pollTimer = timer
        timer.resume()
    }

    private func flushPendingVolumes() {
        lock.lock()
        let pending = pendingVolumeByTab
        pendingVolumeByTab.removeAll()
        volumeFlushScheduled = false
        let active = isStarted
        lock.unlock()

        guard active else { return }
        for (tabId, update) in pending {
            executeCommand(
                action: "setVolume",
                tabId: tabId,
                gain: update.gain,
                muted: update.muted,
                deltaSeconds: nil
            )
        }
    }

    private func enqueueAction(
        _ action: String,
        tabId: Int,
        gain: Float?,
        muted: Bool?,
        deltaSeconds: Double?
    ) {
        queue.async { [weak self] in
            self?.executeCommand(action: action, tabId: tabId, gain: gain, muted: muted, deltaSeconds: deltaSeconds)
        }
    }

    private func executeCommand(
        action: String,
        tabId: Int,
        gain: Float?,
        muted: Bool?,
        deltaSeconds: Double?
    ) {
        lock.lock()
        let active = isStarted
        let loc = locationByTabId[tabId]
        lock.unlock()
        guard active else { return }

        guard isSafariRunningCheck() else {
            applyInactiveState()
            return
        }

        let payload = CommandPayload(
            action: action,
            tabId: tabId,
            windowId: loc?.windowId,
            tabIndex: loc?.tabIndex,
            gain: gain,
            muted: muted,
            deltaSeconds: deltaSeconds
        )
        guard let payloadData = try? encoder.encode(payload),
              let payloadJSON = String(data: payloadData, encoding: .utf8) else {
            return
        }

        let dispatchedAt = ContinuousClock.now
        let result = scriptRunner(Self.jxaScript, payloadJSON)
        handleScriptResult(result, wasPoll: false, commandDispatchedAt: dispatchedAt)
    }

    private func performPollOnce(force: Bool = false) {
        lock.lock()
        let active = isStarted
        let hasTrackedTabs = !cachedTabs.isEmpty || !pendingVolumeByTab.isEmpty
        lock.unlock()
        guard active else { return }

        guard isSafariRunningCheck() else {
            applyInactiveState()
            return
        }

        if !force && !hasTrackedTabs && !shouldPollSafariCheck() {
            return
        }

        let result = scriptRunner(Self.jxaScript, Self.pollPayloadJSON)
        handleScriptResult(result, wasPoll: true, commandDispatchedAt: .now)
    }

    private func applyInactiveState() {
        lock.lock()
        let hadTabs = !cachedTabs.isEmpty
        cachedTabs = []
        locationByTabId.removeAll()
        currentStatus = .inactive
        lock.unlock()

        if hadTabs {
            tabBroadcaster.send([])
        }
        safariStatusBroadcaster.sendIfChanged(.inactive)
    }

    private func handleScriptResult(
        _ result: SafariScriptResult,
        wasPoll: Bool,
        commandDispatchedAt: ContinuousClock.Instant
    ) {
        if let permissionStatus = classifyStderrPermission(result.stderr) {
            updateStatusOnly(permissionStatus, clearTabs: wasPoll)
            return
        }

        let trimmedOut = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmedOut.data(using: .utf8),
              let decoded = try? decoder.decode(JXAResponse.self, from: data) else {
            if !result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Self.logger.debug("Safari JXA stderr: \(result.stderr, privacy: .public)")
            }
            return
        }

        if let errorDetail = decoded.errorDetail, !errorDetail.isEmpty {
            Self.logger.debug("Safari JXA diagnostic: \(errorDetail, privacy: .public)")
        }

        switch decoded.status {
        case "inactive":
            applyInactiveState()
        case "needsJavaScriptPermission":
            updateStatusOnly(.needsJavaScriptPermission, clearTabs: wasPoll)
        case "needsAutomationPermission":
            updateStatusOnly(.needsAutomationPermission, clearTabs: wasPoll)
        case "ok":
            if let singleWire = decoded.tab {
                let singleTab = makeBrowserTab(from: singleWire)
                let loc: TabLocation? = if let winId = singleWire.windowId, let tabIdx = singleWire.tabIndex {
                    TabLocation(windowId: winId, tabIndex: tabIdx)
                } else {
                    nil
                }
                updateSingleTabFromCommand(singleTab, location: loc, dispatchedAt: commandDispatchedAt)
                return
            }
            if let removedId = decoded.removedTabId {
                removeSingleTabFromReset(removedId)
                return
            }
            guard let rawTabs = decoded.tabs else {
                if wasPoll {
                    updateConnectedTabs([], locations: [:])
                }
                return
            }
            var nextTabs: [BrowserTab] = []
            var nextLocations: [Int: TabLocation] = [:]
            var seenTabIDs = Set<Int>()
            for wire in rawTabs {
                guard seenTabIDs.insert(wire.tabId).inserted else {
                    continue
                }
                let browserTab = makeBrowserTab(from: wire)
                nextTabs.append(browserTab)
                if let winId = wire.windowId, let tabIdx = wire.tabIndex {
                    nextLocations[wire.tabId] = TabLocation(windowId: winId, tabIndex: tabIdx)
                }
            }
            updateConnectedTabs(nextTabs, locations: nextLocations)
        default:
            break
        }
    }

    private func makeBrowserTab(from wire: JXAWireTab) -> BrowserTab {
        BrowserTab(
            clientId: Self.clientId,
            browserName: Self.browserName,
            tabId: wire.tabId,
            windowId: wire.windowId,
            title: wire.title,
            url: wire.url,
            favIconUrl: wire.favIconUrl,
            audible: wire.audible,
            gain: wire.gain,
            isMuted: wire.muted,
            captureState: TabCaptureState(rawValue: wire.captureState) ?? .idle,
            errorMessage: wire.errorMessage,
            isPlaying: wire.isPlaying,
            hasMedia: wire.hasMedia,
            currentTime: wire.currentTime,
            duration: wire.duration,
            mediaTitle: wire.mediaTitle,
            mediaArtist: wire.mediaArtist,
            artworkUrl: wire.artworkUrl,
            supportsBoost: wire.supportsBoost ?? true
        )
    }

    private func updateSingleTabFromCommand(
        _ incoming: BrowserTab,
        location: TabLocation?,
        dispatchedAt: ContinuousClock.Instant
    ) {
        lock.lock()
        var nextTabs = cachedTabs
        var updated = incoming
        let hasPendingVolume = pendingVolumeByTab[incoming.tabId] != nil
        let mutatedWhileInFlight = lastCommandTimeByTab[incoming.tabId].map { $0 > dispatchedAt } ?? false
        if (hasPendingVolume || mutatedWhileInFlight),
           let existingIndex = nextTabs.firstIndex(where: { $0.tabId == updated.tabId }) {
            let prev = nextTabs[existingIndex]
            updated.gain = prev.gain
            updated.isMuted = prev.isMuted
            updated.isPlaying = prev.isPlaying
            updated.currentTime = prev.currentTime
        }
        if let pending = pendingVolumeByTab[updated.tabId] {
            updated.gain = pending.gain
            if let muted = pending.muted {
                updated.isMuted = muted
            }
        }
        if let index = nextTabs.firstIndex(where: { $0.tabId == updated.tabId }) {
            nextTabs[index] = updated
        } else {
            nextTabs.append(updated)
            nextTabs.sort { ($0.windowId ?? 0, $0.tabId) < ($1.windowId ?? 0, $1.tabId) }
        }
        if let location {
            locationByTabId[updated.tabId] = location
        }
        let nextStatus = SafariBridgeStatus.connected(tabCount: nextTabs.count)
        let changed = cachedTabs != nextTabs
        cachedTabs = nextTabs
        currentStatus = nextStatus
        lock.unlock()

        if changed {
            tabBroadcaster.sendIfChanged(nextTabs)
        }
        safariStatusBroadcaster.sendIfChanged(nextStatus)
    }

    private func removeSingleTabFromReset(_ tabId: Int) {
        lock.lock()
        let beforeCount = cachedTabs.count
        cachedTabs.removeAll { $0.tabId == tabId }
        locationByTabId.removeValue(forKey: tabId)
        lastCommandTimeByTab.removeValue(forKey: tabId)
        let nextStatus = SafariBridgeStatus.connected(tabCount: cachedTabs.count)
        let snapshot = cachedTabs
        let changed = snapshot.count != beforeCount
        currentStatus = nextStatus
        lock.unlock()

        if changed {
            tabBroadcaster.sendIfChanged(snapshot)
        }
        safariStatusBroadcaster.sendIfChanged(nextStatus)
    }

    private func updateStatusOnly(_ status: SafariBridgeStatus, clearTabs: Bool) {
        lock.lock()
        currentStatus = status
        let shouldClear = clearTabs && !cachedTabs.isEmpty
        if shouldClear {
            cachedTabs = []
            locationByTabId.removeAll()
        }
        lock.unlock()

        if shouldClear {
            tabBroadcaster.send([])
        }
        safariStatusBroadcaster.sendIfChanged(status)
    }

    private func updateConnectedTabs(_ rawTabs: [BrowserTab], locations: [Int: TabLocation]) {
        let now = ContinuousClock.now
        let nextStatus = SafariBridgeStatus.connected(tabCount: rawTabs.count)

        lock.lock()
        let previousById = Dictionary(cachedTabs.map { ($0.tabId, $0) }, uniquingKeysWith: { latest, _ in latest })
        let mergedTabs: [BrowserTab] = rawTabs.map { incoming in
            var tab = incoming
            let hasPendingVolume = pendingVolumeByTab[tab.tabId] != nil
            let recentlyMutated = lastCommandTimeByTab[tab.tabId].map { now - $0 < .milliseconds(350) } ?? false
            if (hasPendingVolume || recentlyMutated), let prev = previousById[tab.tabId] {
                tab.gain = prev.gain
                tab.isMuted = prev.isMuted
                tab.isPlaying = prev.isPlaying
                tab.currentTime = prev.currentTime
            }
            return tab
        }
        let sorted = mergedTabs.sorted {
            ($0.windowId ?? 0, $0.tabId) < ($1.windowId ?? 0, $1.tabId)
        }
        let tabsChanged = cachedTabs != sorted
        cachedTabs = sorted
        locationByTabId = locations
        currentStatus = nextStatus
        let liveIds = Set(sorted.map(\.tabId))
        lastCommandTimeByTab = lastCommandTimeByTab.filter { liveIds.contains($0.key) }
        lock.unlock()

        if tabsChanged {
            tabBroadcaster.send(sorted)
        }
        safariStatusBroadcaster.sendIfChanged(nextStatus)
    }

    private func cachedGain(for tabId: Int) -> Float {
        lock.lock()
        defer { lock.unlock() }
        return cachedTabs.first(where: { $0.tabId == tabId })?.gain ?? GainLimits.unity
    }

    private func mutateCachedTab(tabId: Int, transform: (inout BrowserTab) -> Void) {
        lock.lock()
        var snapshot: [BrowserTab]?
        if let index = cachedTabs.firstIndex(where: { $0.tabId == tabId }) {
            var updated = cachedTabs[index]
            transform(&updated)
            cachedTabs[index] = updated
            snapshot = cachedTabs
        }
        lock.unlock()

        if let snapshot {
            tabBroadcaster.send(snapshot)
        }
    }

    private func classifyStderrPermission(_ stderr: String) -> SafariBridgeStatus? {
        let lower = stderr.lowercased()
        if lower.contains("-1743") || lower.contains("not authorized to send apple events") || lower.contains("no está autorizado") {
            return .needsAutomationPermission
        }
        if lower.contains("allow javascript from apple events") ||
            lower.contains("permitir javascript desde eventos apple") ||
            lower.contains("javascript from apple events") {
            return .needsJavaScriptPermission
        }
        return nil
    }

    // MARK: - Subprocess Execution

    private static func runOsascript(script: String, payloadJSON: String) -> SafariScriptResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript"]

        var env = ProcessInfo.processInfo.environment
        env["MYSOUND_SAFARI_PAYLOAD"] = payloadJSON
        process.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        let doneSem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSem.signal()
        }

        do {
            try process.run()
        } catch {
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            return SafariScriptResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        try? inPipe.fileHandleForWriting.write(contentsOf: Self.jxaScriptData)
        try? inPipe.fileHandleForWriting.close()

        final class PipeCaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            private var out = Data()
            private var err = Data()

            func setOut(_ data: Data) {
                lock.lock()
                out = data
                lock.unlock()
            }

            func setErr(_ data: Data) {
                lock.lock()
                err = data
                lock.unlock()
            }

            func snapshot() -> (out: Data, err: Data) {
                lock.lock()
                defer { lock.unlock() }
                return (out, err)
            }
        }

        let ioGroup = DispatchGroup()
        let captureBox = PipeCaptureBox()

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            captureBox.setOut(readBounded(handle: outPipe.fileHandleForReading, limit: maxOutputBytes))
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            captureBox.setErr(readBounded(handle: errPipe.fileHandleForReading, limit: maxOutputBytes))
            ioGroup.leave()
        }

        let timedOut = doneSem.wait(timeout: .now() + scriptTimeoutSeconds) == .timedOut
        if timedOut {
            process.terminate()
            if doneSem.wait(timeout: .now() + 0.3) == .timedOut {
                let childPid = process.processIdentifier
                if childPid > 0 {
                    kill(childPid, SIGKILL)
                }
                _ = doneSem.wait(timeout: .now() + 0.3)
            }
        }

        let ioFinished = ioGroup.wait(timeout: .now() + 0.5) == .success
        if ioFinished {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }
        let captured = captureBox.snapshot()
        let stdoutStr = String(data: captured.out, encoding: .utf8) ?? ""
        let stderrStr = timedOut ? "Safari script timed out" : (String(data: captured.err, encoding: .utf8) ?? "")

        if !stderrStr.isEmpty {
            Self.logger.debug("Safari osascript stderr (exit \(timedOut ? -1 : process.terminationStatus)): \(stderrStr, privacy: .public)")
        }

        return SafariScriptResult(
            exitCode: timedOut ? -1 : process.terminationStatus,
            stdout: stdoutStr,
            stderr: stderrStr
        )
    }

    private static func readBounded(handle: FileHandle, limit: Int) -> Data {
        var buffer = Data()
        while buffer.count < limit {
            guard let chunk = try? handle.read(upToCount: min(16_384, limit - buffer.count)),
                  !chunk.isEmpty else {
                break
            }
            buffer.append(chunk)
        }
        return buffer
    }

    // MARK: - Static JXA Script

    private static let jxaScript = #"""
ObjC.import("Foundation");

function readPayload() {
  var env = $.NSProcessInfo.processInfo.environment;
  var rawObj = env.objectForKey("MYSOUND_SAFARI_PAYLOAD");
  if (!rawObj) return { action: "poll" };
  try {
    return JSON.parse(ObjC.unwrap(rawObj));
  } catch (e) {
    return { action: "poll" };
  }
}

function evalTabJS(Safari, tab, code) {
  return Safari.doJavaScript(code, { in: tab });
}

function classifyError(err) {
  var msg = String(err && (err.message || err) || "").toLowerCase();
  var num = err && typeof err.errorNumber === "number" ? err.errorNumber : 0;
  if (num === -1743 || msg.indexOf("-1743") !== -1 || msg.indexOf("not authorized to send apple events") !== -1 || msg.indexOf("no está autorizado") !== -1) {
    return "needsAutomationPermission";
  }
  if (msg.indexOf("allow javascript from apple events") !== -1 ||
      msg.indexOf("permitir javascript desde eventos apple") !== -1 ||
      (msg.indexOf("javascript") !== -1 && (msg.indexOf("apple events") !== -1 || msg.indexOf("eventos apple") !== -1))) {
    return "needsJavaScriptPermission";
  }
  return null;
}

var PAGE_COMMAND_FN = function(cmd) {
  try {
    var STATE_SYM = Symbol.for("com.mysound.state.v1");
    if (cmd.action === "checkId") {
      var stCheck = window[STATE_SYM];
      return (stCheck && stCheck.tabId === cmd.tabId) ? "MATCH" : "NO";
    }

    var st = window[STATE_SYM];
    if (!st) {
      st = {
        tabId: Math.floor(100000000 + Math.random() * 899999999),
        gain: 1.0,
        muted: false,
        pausedByUser: false,
        boostActive: false,
        boostPendingResume: false,
        boostCorsBlocked: false,
        boostBlockedReason: null,
        unlockHooked: false,
        hasOverride: false,
        ctx: null,
        gainNode: null,
        clipCurve: null,
        sources: [],
        hooked: false
      };
      Object.defineProperty(window, STATE_SYM, {
        value: st,
        writable: true,
        configurable: true,
        enumerable: false
      });
    }

    function pruneDetachedSources() {
      if (!st.sources || st.sources.length === 0) return;
      var alive = [];
      for (var i = 0; i < st.sources.length; i++) {
        if (st.sources[i] && st.sources[i].isConnected) {
          alive.push(st.sources[i]);
        }
      }
      st.sources = alive;
    }

    function collectMedia() {
      var found = [];
      var direct = document.querySelectorAll("video, audio");
      for (var i = 0; i < direct.length; i++) found.push(direct[i]);
      if (found.length > 0) return found;

      var queue = [{ root: document, depth: 0 }];
      var scanned = 0;
      while (queue.length > 0 && scanned < 800) {
        var cur = queue.shift();
        var matches = cur.root.querySelectorAll("video, audio");
        for (var m = 0; m < matches.length; m++) found.push(matches[m]);
        if (found.length > 0 || cur.depth >= 2) continue;
        var tw = document.createTreeWalker(cur.root, 1);
        var n = tw.nextNode();
        while (n && scanned < 800) {
          scanned++;
          if (n.tagName && n.tagName.indexOf("-") !== -1 && n.shadowRoot) {
            queue.push({ root: n.shadowRoot, depth: cur.depth + 1 });
          }
          n = tw.nextNode();
        }
      }
      return found;
    }

    function hasMediaSessionTitle() {
      try {
        return Boolean(navigator.mediaSession && navigator.mediaSession.metadata && String(navigator.mediaSession.metadata.title || "").trim());
      } catch (e) { return false; }
    }

    function isControllable(el) {
      if (el.srcObject != null) return false;
      var dur = Number(el.duration);
      if (isFinite(dur) && dur > 0 && dur < 5.0 && !hasMediaSessionTitle()) return false;
      if (st.hasOverride) return true;
      if (!el.muted && el.volume > 0.001) return true;
      try {
        if (navigator.mediaSession && navigator.mediaSession.playbackState === "playing") return true;
      } catch (e) {}
      return false;
    }

    function score(el, checkRect) {
      var s = 0;
      if (!el.paused && !el.ended) s += 1000;
      if (!el.muted && el.volume > 0.001) s += 200;
      if (el.readyState >= 2) s += 100;
      if (el.tagName === "VIDEO") {
        if (!el.hidden && el.videoWidth > 0 && el.videoHeight > 0) {
          s += 50;
        } else if (checkRect) {
          var r = el.getBoundingClientRect();
          if (r.width > 10 && r.height > 10) s += 50;
        }
      }
      if (isFinite(el.duration) && el.duration > 0) s += 20;
      if (el.currentTime > 0) s += 10;
      return s;
    }

    function pickPrimary(elements, includeSilent) {
      var nonCall = [];
      var msTitle = hasMediaSessionTitle();
      for (var i = 0; i < elements.length; i++) {
        var el = elements[i];
        if (el.srcObject != null) continue;
        var dur = Number(el.duration);
        if (isFinite(dur) && dur > 0 && dur < 5.0 && !msTitle) continue;
        nonCall.push(el);
      }
      var controllable = [];
      for (var j = 0; j < nonCall.length; j++) {
        if (isControllable(nonCall[j])) controllable.push(nonCall[j]);
      }
      var pool = controllable.length > 0 ? controllable : (includeSilent ? nonCall : []);
      if (pool.length === 0) return null;
      if (pool.length === 1) return pool[0];
      var best = pool[0];
      var bestS = score(best, true);
      for (var k = 1; k < pool.length; k++) {
        var sc = score(pool[k], true);
        if (sc > bestS) { best = pool[k]; bestS = sc; }
      }
      return best;
    }

    function makeSoftClipCurve() {
      if (st.clipCurve) return st.clipCurve;
      var samples = 4096;
      var curve = new Float32Array(samples);
      var k = 0.85;
      for (var i = 0; i < samples; i++) {
        var x = (i * 2) / (samples - 1) - 1;
        var ax = Math.abs(x);
        if (ax <= k) {
          curve[i] = x;
        } else {
          var sign = x < 0 ? -1 : 1;
          var excess = (ax - k) / (1 - k);
          curve[i] = sign * (k + (1 - k) * Math.tanh(excess));
        }
      }
      st.clipCurve = curve;
      return curve;
    }

    function isSafeSourceUrl(rawUrl, el) {
      if (!rawUrl) return false;
      if (rawUrl.indexOf("blob:") === 0 || rawUrl.indexOf("data:") === 0) return true;
      if (el.crossOrigin) return true;
      try {
        return new URL(rawUrl, location.href).origin === location.origin;
      } catch (e) {
        return false;
      }
    }

    function isCorsSafeForWebAudio(el) {
      try {
        var curSrc = String(el.currentSrc || "").trim();
        if (curSrc) return isSafeSourceUrl(curSrc, el);

        var directSrc = String(el.src || "").trim();
        if (directSrc) return isSafeSourceUrl(directSrc, el);

        var sourceEls = el.querySelectorAll("source");
        if (!sourceEls || sourceEls.length === 0) return false;
        var sawSourceUrl = false;
        for (var i = 0; i < sourceEls.length; i++) {
          var sUrl = String(sourceEls[i].src || "").trim();
          if (!sUrl) continue;
          sawSourceUrl = true;
          if (!isSafeSourceUrl(sUrl, el)) return false;
        }
        return sawSourceUrl;
      } catch (e) {
        return false;
      }
    }

    function attachUnlockListeners() {
      if (st.unlockHooked) return;
      st.unlockHooked = true;
      var onGesture = function() {
        if (!st.ctx || st.ctx.state === "running") return;
        st.ctx.resume().then(function() {
          if (st.ctx && st.ctx.state === "running" && st.gain > 1.005) {
            applyGainToElements(collectMedia());
          }
        }).catch(function(){});
      };
      document.addEventListener("pointerdown", onGesture, true);
      document.addEventListener("keydown", onGesture, true);
      document.addEventListener("click", onGesture, true);
    }

    function ensureWebAudioPipeline(elements) {
      try {
        var AC = window.AudioContext || window.webkitAudioContext;
        if (!AC) return false;
        pruneDetachedSources();

        var hasCorsEligible = false;
        for (var c = 0; c < elements.length; c++) {
          if (st.sources.indexOf(elements[c]) !== -1 || isCorsSafeForWebAudio(elements[c])) {
            hasCorsEligible = true;
            break;
          }
        }
        if (!hasCorsEligible) {
          st.boostCorsBlocked = true;
          st.boostPendingResume = false;
          st.boostBlockedReason = "Este reproductor no permite amplificar >100% por CORS (máximo 100%).";
          return false;
        }
        st.boostCorsBlocked = false;

        if (!st.ctx) {
          st.ctx = new AC();
          st.gainNode = st.ctx.createGain();
          st.gainNode.gain.setValueAtTime(1.0, st.ctx.currentTime);
          var shaper = st.ctx.createWaveShaper();
          shaper.curve = makeSoftClipCurve();
          shaper.oversample = "none";
          st.gainNode.connect(shaper);
          shaper.connect(st.ctx.destination);
        }

        if (st.ctx.state !== "running") {
          attachUnlockListeners();
          st.boostPendingResume = true;
          st.boostBlockedReason = "Haz clic brevemente dentro de la pestaña de Safari para habilitar Boost >100%.";
          if (st.ctx.resume) {
            st.ctx.resume().then(function() {
              if (st.ctx && st.ctx.state === "running" && (st.gain > 1.005 || st.boostActive)) {
                applyGainToElements(collectMedia());
              }
            }).catch(function(){});
          }
          // CRITICAL: Never route createMediaElementSource into a suspended AudioContext (would silence audio).
          return st.sources.length > 0 && st.boostActive;
        }

        st.boostPendingResume = false;
        st.boostBlockedReason = null;

        var attachedAny = false;
        for (var i = 0; i < elements.length; i++) {
          var el = elements[i];
          if (st.sources.indexOf(el) !== -1) {
            attachedAny = true;
            continue;
          }
          if (!isCorsSafeForWebAudio(el)) continue;
          try {
            var srcNode = st.ctx.createMediaElementSource(el);
            srcNode.connect(st.gainNode);
            st.sources.push(el);
            attachedAny = true;
          } catch (e) {}
        }
        return attachedAny;
      } catch (e) {
        return false;
      }
    }

    function applyGainToElements(elements) {
      var effective = st.muted ? 0.0 : Math.min(2.0, Math.max(0.0, st.gain));
      if (effective <= 1.005) {
        st.boostPendingResume = false;
        st.boostCorsBlocked = false;
        st.boostBlockedReason = null;
      }
      if (effective > 1.005 || st.boostActive) {
        var ready = ensureWebAudioPipeline(elements);
        if (ready && st.gainNode && st.ctx && st.ctx.state === "running") {
          st.boostActive = true;
          st.boostPendingResume = false;
          st.boostCorsBlocked = false;
          st.boostBlockedReason = null;
          st.gainNode.gain.setTargetAtTime(effective, st.ctx.currentTime, 0.015);
          for (var i = 0; i < elements.length; i++) {
            try {
              if (st.sources.indexOf(elements[i]) !== -1) {
                elements[i].volume = 1.0;
                elements[i].muted = st.muted;
              } else {
                elements[i].volume = Math.min(1.0, effective);
                elements[i].muted = st.muted;
              }
            } catch (e) {}
          }
          return;
        }
      }
      var directVol = Math.min(1.0, Math.max(0.0, effective));
      for (var j = 0; j < elements.length; j++) {
        try {
          elements[j].volume = directVol;
          elements[j].muted = st.muted;
        } catch (e) {}
      }
    }

    function attachHooksIfNeeded() {
      if (st.hooked) return;
      st.hooked = true;
      var reapply = function() {
        if (!st.hasOverride) return;
        applyGainToElements(collectMedia());
      };
      document.addEventListener("play", reapply, true);
      document.addEventListener("loadedmetadata", reapply, true);
    }

    function buildSnapshotJSON(elements, forceIncludeSilent) {
      if (elements.length === 0 && !st.hasOverride && !st.pausedByUser) {
        return "";
      }

      var hasAnyActiveAudio = false;
      for (var idx = 0; idx < elements.length; idx++) {
        var mel = elements[idx];
        if (!mel.paused && !mel.ended && !mel.muted && mel.volume > 0.001) {
          hasAnyActiveAudio = true;
          break;
        }
      }

      var primary = pickPrimary(elements, st.pausedByUser || forceIncludeSilent);
      var tracked = hasAnyActiveAudio || st.hasOverride || st.pausedByUser || (primary && !primary.paused && !primary.ended);
      if (!tracked) {
        return "";
      }

      var msMeta = (navigator.mediaSession && navigator.mediaSession.metadata) || null;
      var rawTitle = msMeta && typeof msMeta.title === "string" ? msMeta.title.trim() : "";
      var rawArtist = msMeta && typeof msMeta.artist === "string" ? msMeta.artist.trim() : "";
      var artworkUrl = null;
      if (msMeta && Array.isArray(msMeta.artwork) && msMeta.artwork.length > 0) {
        var artEntry = msMeta.artwork[msMeta.artwork.length - 1] || msMeta.artwork[0];
        if (artEntry && typeof artEntry.src === "string" && artEntry.src.indexOf("https://") === 0) {
          artworkUrl = artEntry.src;
        }
      }

      var favIconUrl = null;
      try {
        var iconEl = document.querySelector('link[rel~="icon"], link[rel="shortcut icon"], link[rel="apple-touch-icon"]');
        if (iconEl && iconEl.href && iconEl.href.indexOf("https://") === 0) {
          favIconUrl = iconEl.href;
        } else if (location.protocol === "https:" && location.host) {
          favIconUrl = location.origin + "/favicon.ico";
        }
      } catch (e) {}

      var isPlaying = primary ? (!primary.paused && !primary.ended) : hasAnyActiveAudio;
      if (isPlaying) st.pausedByUser = false;

      var curTime = null;
      var totalDur = null;
      if (primary) {
        if (isFinite(primary.currentTime) && primary.currentTime >= 0) {
          curTime = Math.min(31536000, primary.currentTime);
        }
        if (isFinite(primary.duration) && primary.duration > 0) {
          totalDur = Math.min(31536000, primary.duration);
        }
      }

      var cState = "idle";
      var errMsg = null;
      var supportsBoost = true;
      var sawSourceElement = false;
      var anyBoostEligible = false;
      pruneDetachedSources();
      for (var bi = 0; bi < elements.length; bi++) {
        var bel = elements[bi];
        if (st.sources.indexOf(bel) !== -1) {
          sawSourceElement = true;
          anyBoostEligible = true;
          break;
        }
        var hasUrl = Boolean(String(bel.currentSrc || "").trim() || String(bel.src || "").trim() || bel.querySelector("source"));
        if (hasUrl) {
          sawSourceElement = true;
          if (isCorsSafeForWebAudio(bel)) {
            anyBoostEligible = true;
            break;
          }
        }
      }
      if (sawSourceElement && !anyBoostEligible) {
        supportsBoost = false;
        st.boostCorsBlocked = true;
        if (st.gain > 1.0) {
          st.gain = 1.0;
          st.hasOverride = st.muted;
        }
      }

      if (st.boostActive) {
        cState = "active";
      } else if (st.gain > 1.005 && st.boostPendingResume) {
        cState = "needsActivation";
        errMsg = st.boostBlockedReason;
      } else if (st.gain > 1.005 && st.boostCorsBlocked) {
        cState = "error";
        errMsg = st.boostBlockedReason;
      }

      return JSON.stringify({
        tabId: st.tabId,
        audible: hasAnyActiveAudio || (primary ? (!primary.paused && !primary.ended && !st.muted) : false),
        gain: supportsBoost ? st.gain : Math.min(1.0, st.gain),
        muted: st.muted,
        captureState: cState,
        errorMessage: errMsg,
        isPlaying: isPlaying,
        hasMedia: Boolean(primary),
        currentTime: curTime,
        duration: totalDur,
        mediaTitle: rawTitle || null,
        mediaArtist: rawArtist || null,
        artworkUrl: artworkUrl,
        favIconUrl: favIconUrl,
        supportsBoost: supportsBoost
      });
    }

    var elements = collectMedia();

    if (cmd.action === "setVolume" || cmd.action === "setMute" || cmd.action === "resetTab") {
      if (cmd.action === "resetTab") {
        st.gain = 1.0;
        st.muted = false;
        st.hasOverride = false;
        st.pausedByUser = false;
      } else {
        if (typeof cmd.gain === "number" && isFinite(cmd.gain)) {
          st.gain = Math.min(2.0, Math.max(0.0, cmd.gain));
        }
        if (typeof cmd.muted === "boolean") {
          st.muted = cmd.muted;
        }
        st.hasOverride = Math.abs(st.gain - 1.0) > 0.0005 || st.muted;
      }
      attachHooksIfNeeded();
      applyGainToElements(elements);
      return buildSnapshotJSON(elements, cmd.action !== "resetTab");
    }

    if (cmd.action === "togglePlayPause") {
      var p = pickPrimary(elements, true);
      if (!p) return "NO_MEDIA";
      if (p.paused || p.ended) {
        st.pausedByUser = false;
        p.play().catch(function(){});
      } else {
        st.pausedByUser = true;
        p.pause();
      }
      return buildSnapshotJSON(elements, true);
    }

    if (cmd.action === "seekBy") {
      var pSeek = pickPrimary(elements, true);
      if (!pSeek) return "NO_MEDIA";
      var delta = Number(cmd.deltaSeconds) || 0;
      var cur = isFinite(pSeek.currentTime) ? pSeek.currentTime : 0;
      var next = Math.max(0, cur + delta);
      if (isFinite(pSeek.duration) && pSeek.duration > 0) next = Math.min(pSeek.duration, next);
      pSeek.currentTime = next;
      return buildSnapshotJSON(elements, true);
    }

    if (cmd.action === "poll") {
      return buildSnapshotJSON(elements, false);
    }

    return "";
  } catch (e) {
    return "";
  }
};

var PAGE_BOOTSTRAP_SRC = "(" + PAGE_COMMAND_FN.toString() + ")";
var BRIDGE_SYMBOL_EXPR = 'Symbol.for("com.mysound.bridge.v1")';

function invokePageCommand(Safari, tab, cmdObj) {
  var cmdLiteral = JSON.stringify(cmdObj);
  var fastCode = "(function(k){return window[k]?window[k](" + cmdLiteral + "):'__MYSOUND_UNINSTALLED__';})(" + BRIDGE_SYMBOL_EXPR + ");";
  var res = evalTabJS(Safari, tab, fastCode);
  if (res === "__MYSOUND_UNINSTALLED__") {
    var installCode = "(function(k,fn){Object.defineProperty(window,k,{value:fn,writable:true,configurable:true,enumerable:false});return window[k](" + cmdLiteral + ");})(" + BRIDGE_SYMBOL_EXPR + "," + PAGE_BOOTSTRAP_SRC + ");";
    res = evalTabJS(Safari, tab, installCode);
  }
  return res;
}

function makeWireTab(winId, tabIndex, tabUrl, tab, raw) {
  if (!raw || typeof raw !== "string") return null;
  var parsed = null;
  try { parsed = JSON.parse(raw); } catch (e) { return null; }
  if (!parsed || typeof parsed.tabId !== "number") return null;

  var tabTitle = tabUrl;
  try {
    var tName = String(tab.name() || "").trim();
    if (tName) tabTitle = tName;
  } catch (e) {}

  return {
    tabId: parsed.tabId,
    windowId: winId,
    tabIndex: tabIndex,
    title: tabTitle,
    url: tabUrl,
    favIconUrl: parsed.favIconUrl || null,
    audible: Boolean(parsed.audible),
    gain: typeof parsed.gain === "number" ? parsed.gain : 1.0,
    muted: Boolean(parsed.muted),
    captureState: parsed.captureState || "idle",
    errorMessage: parsed.errorMessage || null,
    isPlaying: typeof parsed.isPlaying === "boolean" ? parsed.isPlaying : null,
    hasMedia: typeof parsed.hasMedia === "boolean" ? parsed.hasMedia : null,
    currentTime: typeof parsed.currentTime === "number" ? parsed.currentTime : null,
    duration: typeof parsed.duration === "number" ? parsed.duration : null,
    mediaTitle: parsed.mediaTitle || null,
    mediaArtist: parsed.mediaArtist || null,
    artworkUrl: parsed.artworkUrl || null,
    supportsBoost: typeof parsed.supportsBoost === "boolean" ? parsed.supportsBoost : true
  };
}

function run() {
  var payload = readPayload();
  var Safari = Application("Safari");
  if (!Safari.running()) {
    return JSON.stringify({ status: "inactive", tabs: [] });
  }

  var windows;
  try {
    windows = Safari.windows();
  } catch (e) {
    var mapped = classifyError(e);
    if (mapped) return JSON.stringify({ status: mapped, tabs: [] });
    return JSON.stringify({ status: "inactive", tabs: [], errorDetail: String(e && (e.message || e) || "") });
  }

  if (payload.action === "poll") {
    var outTabs = [];
    var sawJSPermissionError = false;
    var firstUnexpectedError = null;
    for (var w = 0; w < windows.length; w++) {
      var win = windows[w];
      var winId = w + 1;
      try { winId = Number(win.id()) || (w + 1); } catch (e) {}
      var tabs = [];
      try { tabs = win.tabs(); } catch (e) { continue; }
      for (var t = 0; t < tabs.length; t++) {
        var tab = tabs[t];
        var tabUrl = "";
        try { tabUrl = String(tab.url() || ""); } catch (e) { continue; }
        if (!(tabUrl.indexOf("https://") === 0 || tabUrl.indexOf("http://") === 0)) continue;

        var raw;
        try {
          raw = invokePageCommand(Safari, tab, { action: "poll" });
        } catch (err) {
          var errKind = classifyError(err);
          if (errKind === "needsAutomationPermission") {
            return JSON.stringify({ status: errKind, tabs: [] });
          }
          if (errKind === "needsJavaScriptPermission") {
            sawJSPermissionError = true;
          } else if (!firstUnexpectedError) {
            firstUnexpectedError = String(err && (err.message || err) || "");
          }
          continue;
        }
        var formatted = makeWireTab(winId, t + 1, tabUrl, tab, raw);
        if (formatted) outTabs.push(formatted);
      }
    }
    if (outTabs.length === 0 && sawJSPermissionError) {
      return JSON.stringify({ status: "needsJavaScriptPermission", tabs: [] });
    }
    return JSON.stringify({ status: "ok", tabs: outTabs, errorDetail: firstUnexpectedError });
  }

  // Targeted tab actions (setVolume, setMute, resetTab, togglePlayPause, seekBy, focusTab)
  var targetWin = null;
  var targetTab = null;
  var targetWinId = 1;
  var targetTabIndex = 1;
  var targetUrl = "";

  if (typeof payload.windowId === "number" && typeof payload.tabIndex === "number") {
    for (var wi = 0; wi < windows.length; wi++) {
      var candWin = windows[wi];
      var cid = wi + 1;
      try { cid = Number(candWin.id()) || (wi + 1); } catch (e) {}
      if (cid === payload.windowId) {
        try {
          var candTabs = candWin.tabs();
          var candTab = candTabs[payload.tabIndex - 1];
          if (candTab) {
            var chk = invokePageCommand(Safari, candTab, { action: "checkId", tabId: payload.tabId });
            if (chk === "MATCH") {
              targetWin = candWin;
              targetTab = candTab;
              targetWinId = cid;
              targetTabIndex = payload.tabIndex;
              try { targetUrl = String(candTab.url() || ""); } catch (e) {}
              break;
            }
          }
        } catch (e) {}
      }
    }
  }

  if (!targetTab) {
    var sawScanJSError = false;
    for (var w2 = 0; w2 < windows.length && !targetTab; w2++) {
      var cWin = windows[w2];
      var cWinId = w2 + 1;
      try { cWinId = Number(cWin.id()) || (w2 + 1); } catch (e) {}
      var cTabs = [];
      try { cTabs = cWin.tabs(); } catch (e) { continue; }
      for (var t2 = 0; t2 < cTabs.length; t2++) {
        var cTab = cTabs[t2];
        var cUrl = "";
        try { cUrl = String(cTab.url() || ""); } catch (e) { continue; }
        if (!(cUrl.indexOf("https://") === 0 || cUrl.indexOf("http://") === 0)) continue;
        try {
          if (invokePageCommand(Safari, cTab, { action: "checkId", tabId: payload.tabId }) === "MATCH") {
            targetWin = cWin;
            targetTab = cTab;
            targetWinId = cWinId;
            targetTabIndex = t2 + 1;
            targetUrl = cUrl;
            break;
          }
        } catch (err2) {
          var errKind2 = classifyError(err2);
          if (errKind2 === "needsAutomationPermission") {
            return JSON.stringify({ status: errKind2, tabs: [] });
          }
          if (errKind2 === "needsJavaScriptPermission") {
            sawScanJSError = true;
          }
        }
      }
    }
    if (!targetTab && sawScanJSError) {
      return JSON.stringify({ status: "needsJavaScriptPermission", tabs: [] });
    }
  }

  if (!targetTab) {
    return JSON.stringify({ status: "ok" });
  }

  if (payload.action === "focusTab") {
    try {
      targetWin.currentTab = targetTab;
      targetWin.index = 1;
      Safari.activate();
    } catch (e) {}
    return JSON.stringify({ status: "ok" });
  }

  try {
    var actionRaw = invokePageCommand(Safari, targetTab, {
      action: payload.action,
      gain: payload.gain,
      muted: payload.muted,
      deltaSeconds: payload.deltaSeconds
    });
    var updatedTab = makeWireTab(targetWinId, targetTabIndex, targetUrl, targetTab, actionRaw);
    if (updatedTab) {
      return JSON.stringify({ status: "ok", tab: updatedTab });
    }
    if (payload.action === "resetTab") {
      return JSON.stringify({ status: "ok", removedTabId: payload.tabId });
    }
  } catch (err3) {
    var errKind3 = classifyError(err3);
    if (errKind3) return JSON.stringify({ status: errKind3, tabs: [] });
  }

  return JSON.stringify({ status: "ok" });
}

run();
"""#
}
