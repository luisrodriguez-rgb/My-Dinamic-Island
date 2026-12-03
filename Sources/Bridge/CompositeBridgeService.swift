import Foundation
import MySoundCore

/// Aggregates Chromium WebSocket extension tabs and native Safari JXA tabs into a single unified
/// `BridgeServiceProtocol` stream, routing per-tab commands strictly to the owning bridge.
public final class CompositeBridgeService: BridgeServiceProtocol, @unchecked Sendable {
    private let websocketBridge: any BridgeServiceProtocol
    private let safariBridge: any BridgeServiceProtocol

    private let lock = NSLock()
    private let tabBroadcaster = StreamBroadcaster<[BrowserTab]>(initialValue: [])
    private var websocketTabs: [BrowserTab] = []
    private var safariTabs: [BrowserTab] = []
    private var streamTasks: [Task<Void, Never>] = []
    private var isStarted = false

    public init(
        websocketBridge: any BridgeServiceProtocol,
        safariBridge: any BridgeServiceProtocol
    ) {
        self.websocketBridge = websocketBridge
        self.safariBridge = safariBridge
    }

    deinit {
        stop()
        tabBroadcaster.finishAll()
    }

    public func start() throws {
        lock.lock()
        guard !isStarted else {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        do {
            try websocketBridge.start()
        } catch {
            lock.lock()
            isStarted = false
            lock.unlock()
            throw error
        }
        try? safariBridge.start()

        let wsStream = websocketBridge.tabUpdates()
        let safariStream = safariBridge.tabUpdates()

        let wsTask = Task { [weak self] in
            for await tabs in wsStream {
                guard !Task.isCancelled else { break }
                self?.updateWebSocketTabs(tabs)
            }
        }
        let safariTask = Task { [weak self] in
            for await tabs in safariStream {
                guard !Task.isCancelled else { break }
                self?.updateSafariTabs(tabs)
            }
        }

        lock.lock()
        streamTasks = [wsTask, safariTask]
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        isStarted = false
        let tasks = streamTasks
        streamTasks.removeAll()
        websocketTabs = []
        safariTabs = []
        lock.unlock()

        for task in tasks {
            task.cancel()
        }
        websocketBridge.stop()
        safariBridge.stop()
        tabBroadcaster.sendIfChanged([])
    }

    public func setTabVolume(clientId: String, tabId: Int, gain: Float) {
        targetBridge(for: clientId).setTabVolume(clientId: clientId, tabId: tabId, gain: gain)
    }

    public func setTabMuted(clientId: String, tabId: Int, muted: Bool) {
        targetBridge(for: clientId).setTabMuted(clientId: clientId, tabId: tabId, muted: muted)
    }

    public func resetTab(clientId: String, tabId: Int) {
        targetBridge(for: clientId).resetTab(clientId: clientId, tabId: tabId)
    }

    public func toggleTabPlayPause(clientId: String, tabId: Int) {
        targetBridge(for: clientId).toggleTabPlayPause(clientId: clientId, tabId: tabId)
    }

    public func seekTab(clientId: String, tabId: Int, deltaSeconds: Double) {
        targetBridge(for: clientId).seekTab(clientId: clientId, tabId: tabId, deltaSeconds: deltaSeconds)
    }

    public func focusTab(clientId: String, tabId: Int) {
        targetBridge(for: clientId).focusTab(clientId: clientId, tabId: tabId)
    }

    public func requestSync() {
        websocketBridge.requestSync()
        safariBridge.requestSync()
    }

    public func resetPinnedExtensions() {
        websocketBridge.resetPinnedExtensions()
    }

    public func tabUpdates() -> AsyncStream<[BrowserTab]> {
        tabBroadcaster.stream()
    }

    public func connectionStateUpdates() -> AsyncStream<BridgeConnectionState> {
        websocketBridge.connectionStateUpdates()
    }

    public func safariStatusUpdates() -> AsyncStream<SafariBridgeStatus> {
        safariBridge.safariStatusUpdates()
    }

    private func targetBridge(for clientId: String) -> any BridgeServiceProtocol {
        clientId == SafariTabBridge.clientId ? safariBridge : websocketBridge
    }

    private func updateWebSocketTabs(_ tabs: [BrowserTab]) {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        websocketTabs = tabs
        let merged = Self.mergeAndSort(websocketTabs: websocketTabs, safariTabs: safariTabs)
        lock.unlock()
        tabBroadcaster.sendIfChanged(merged)
    }

    private func updateSafariTabs(_ tabs: [BrowserTab]) {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        safariTabs = tabs
        let merged = Self.mergeAndSort(websocketTabs: websocketTabs, safariTabs: safariTabs)
        lock.unlock()
        tabBroadcaster.sendIfChanged(merged)
    }

    private static func mergeAndSort(websocketTabs: [BrowserTab], safariTabs: [BrowserTab]) -> [BrowserTab] {
        (websocketTabs + safariTabs).sorted {
            ($0.browserName, $0.clientId, $0.windowId ?? 0, $0.tabId) <
            ($1.browserName, $1.clientId, $1.windowId ?? 0, $1.tabId)
        }
    }
}
