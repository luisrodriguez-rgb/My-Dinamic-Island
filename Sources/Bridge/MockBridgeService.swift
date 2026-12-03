import Foundation
import MySoundCore

/// Deterministic in-memory mock implementation of `BridgeServiceProtocol` for unit and UI tests.
public final class MockBridgeService: BridgeServiceProtocol, @unchecked Sendable {
    public struct RecordedAction: Equatable, Sendable {
        public let clientId: String
        public let action: String
        public let tabId: Int
        public let gain: Float?
        public let muted: Bool?
        public let deltaSeconds: Double?

        public init(
            clientId: String,
            action: String,
            tabId: Int,
            gain: Float? = nil,
            muted: Bool? = nil,
            deltaSeconds: Double? = nil
        ) {
            self.clientId = clientId
            self.action = action
            self.tabId = tabId
            self.gain = gain
            self.muted = muted
            self.deltaSeconds = deltaSeconds
        }
    }

    private let lock = NSLock()
    private let initialConnectionState: BridgeConnectionState
    private let tabBroadcaster: StreamBroadcaster<[BrowserTab]>
    private let connectionStateBroadcaster: StreamBroadcaster<BridgeConnectionState>
    private let safariStatusBroadcaster: StreamBroadcaster<SafariBridgeStatus>

    private var tabs: [BrowserTab]
    private var actions: [RecordedAction] = []
    private var syncRequests = 0
    private var resetPinnedCount = 0

    public init(
        initialTabs: [BrowserTab] = [],
        initialConnectionState: BridgeConnectionState = .listening(port: 48921, connectedClients: 0),
        initialSafariStatus: SafariBridgeStatus = .inactive
    ) {
        self.initialConnectionState = initialConnectionState
        self.tabs = initialTabs
        self.tabBroadcaster = StreamBroadcaster(initialValue: initialTabs)
        self.connectionStateBroadcaster = StreamBroadcaster(initialValue: initialConnectionState)
        self.safariStatusBroadcaster = StreamBroadcaster(initialValue: initialSafariStatus)
    }

    deinit {
        tabBroadcaster.finishAll()
        connectionStateBroadcaster.finishAll()
        safariStatusBroadcaster.finishAll()
    }

    public var recordedActions: [RecordedAction] {
        lock.lock()
        defer { lock.unlock() }
        return actions
    }

    public var requestSyncCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return syncRequests
    }

    public var resetPinnedExtensionsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return resetPinnedCount
    }

    public func setSimulatedTabs(_ tabs: [BrowserTab]) {
        lock.lock()
        self.tabs = tabs
        lock.unlock()
        tabBroadcaster.send(tabs)
    }

    public func setSimulatedConnectionState(_ state: BridgeConnectionState) {
        connectionStateBroadcaster.send(state)
    }

    public func setSimulatedSafariStatus(_ status: SafariBridgeStatus) {
        safariStatusBroadcaster.send(status)
    }

    public func start() throws {
        lock.lock()
        let currentState = connectionStateBroadcaster.latestValue
        lock.unlock()
        if currentState == .stopped {
            let targetState: BridgeConnectionState = if case .stopped = initialConnectionState {
                .listening(port: 48921, connectedClients: 0)
            } else {
                initialConnectionState
            }
            connectionStateBroadcaster.send(targetState)
        }
    }

    public func stop() {
        lock.lock()
        tabs = []
        lock.unlock()
        tabBroadcaster.send([])
        connectionStateBroadcaster.send(.stopped)
    }

    public func setTabVolume(clientId: String, tabId: Int, gain: Float) {
        let clampedGain = GainLimits.clamp(gain)
        mutateTab(
            clientId: clientId,
            tabId: tabId,
            recorded: RecordedAction(
                clientId: clientId,
                action: "setVolume",
                tabId: tabId,
                gain: clampedGain,
                muted: nil
            )
        ) { tab in
            tab.gain = clampedGain
        }
    }

    public func setTabMuted(clientId: String, tabId: Int, muted: Bool) {
        mutateTab(
            clientId: clientId,
            tabId: tabId,
            recorded: RecordedAction(
                clientId: clientId,
                action: "setMute",
                tabId: tabId,
                gain: nil,
                muted: muted
            )
        ) { tab in
            tab.isMuted = muted
        }
    }

    public func resetTab(clientId: String, tabId: Int) {
        mutateTab(
            clientId: clientId,
            tabId: tabId,
            recorded: RecordedAction(
                clientId: clientId,
                action: "resetTab",
                tabId: tabId,
                gain: nil,
                muted: nil
            )
        ) { tab in
            tab.gain = GainLimits.unity
            tab.isMuted = false
            tab.captureState = .idle
            tab.errorMessage = nil
        }
    }

    public func toggleTabPlayPause(clientId: String, tabId: Int) {
        mutateTab(
            clientId: clientId,
            tabId: tabId,
            recorded: RecordedAction(
                clientId: clientId,
                action: "togglePlayPause",
                tabId: tabId
            )
        ) { tab in
            tab.isPlaying = !(tab.isPlaying ?? true)
        }
    }

    public func seekTab(clientId: String, tabId: Int, deltaSeconds: Double) {
        let clamped = ServerMessage.clampedSeekDelta(deltaSeconds)
        mutateTab(
            clientId: clientId,
            tabId: tabId,
            recorded: RecordedAction(
                clientId: clientId,
                action: "seekBy",
                tabId: tabId,
                deltaSeconds: clamped
            )
        ) { tab in
            if let current = tab.currentTime {
                let maxDuration = tab.duration ?? .greatestFiniteMagnitude
                tab.currentTime = min(maxDuration, max(0, current + clamped))
            }
        }
    }

    public func focusTab(clientId: String, tabId: Int) {
        lock.lock()
        actions.append(RecordedAction(clientId: clientId, action: "focusTab", tabId: tabId))
        lock.unlock()
    }

    public func requestSync() {
        lock.lock()
        syncRequests += 1
        lock.unlock()
    }

    public func resetPinnedExtensions() {
        lock.lock()
        resetPinnedCount += 1
        lock.unlock()
    }

    public func tabUpdates() -> AsyncStream<[BrowserTab]> {
        tabBroadcaster.stream()
    }

    public func connectionStateUpdates() -> AsyncStream<BridgeConnectionState> {
        connectionStateBroadcaster.stream()
    }

    public func safariStatusUpdates() -> AsyncStream<SafariBridgeStatus> {
        safariStatusBroadcaster.stream()
    }

    private func mutateTab(
        clientId: String,
        tabId: Int,
        recorded: RecordedAction,
        transform: (inout BrowserTab) -> Void
    ) {
        lock.lock()
        actions.append(recorded)
        var snapshot: [BrowserTab]?
        if let index = tabs.firstIndex(where: { $0.clientId == clientId && $0.tabId == tabId }) {
            var updated = tabs[index]
            transform(&updated)
            tabs[index] = updated
            snapshot = tabs
        }
        lock.unlock()
        if let snapshot {
            tabBroadcaster.send(snapshot)
        }
    }
}
