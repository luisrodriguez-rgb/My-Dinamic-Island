import Foundation
import Testing
@testable import Bridge
@testable import MySoundCore

private func waitUntilCondition(
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(15),
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() {
            return true
        }
        try? await Task.sleep(for: pollInterval)
    }
    return await predicate()
}

private actor StreamBox<Value: Sendable> {
    var values: [Value] = []

    func append(_ value: Value) {
        values.append(value)
    }

    var latest: Value? {
        values.last
    }
}

@Suite("SafariTabBridge & CompositeBridgeService")
struct SafariTabBridgeTests {
    @Test("Parses multi-tab Safari JXA snapshot (song + livestream) independently")
    func multiTabParsingAndStatus() async throws {
        let jxaJSON = #"""
        {
          "status": "ok",
          "tabs": [
            {
              "tabId": 1001001,
              "windowId": 12,
              "tabIndex": 2,
              "title": "Conjunto Chaney - Amor De Primavera",
              "url": "https://www.youtube.com/watch?v=song1",
              "favIconUrl": "https://www.youtube.com/favicon.ico",
              "audible": true,
              "gain": 0.45,
              "muted": false,
              "captureState": "idle",
              "errorMessage": null,
              "isPlaying": true,
              "hasMedia": true,
              "currentTime": 64.0,
              "duration": 337.0,
              "mediaTitle": "Amor De Primavera",
              "mediaArtist": "Conjunto Chaney",
              "artworkUrl": null
            },
            {
              "tabId": 1001002,
              "windowId": 12,
              "tabIndex": 3,
              "title": "LOS DE PETER EN VIVO",
              "url": "https://www.youtube.com/watch?v=live2",
              "favIconUrl": "https://www.youtube.com/favicon.ico",
              "audible": true,
              "gain": 1.4,
              "muted": false,
              "captureState": "active",
              "errorMessage": null,
              "isPlaying": true,
              "hasMedia": true,
              "currentTime": 120.0,
              "duration": null,
              "mediaTitle": "EN VIVO",
              "mediaArtist": "Los De Peter",
              "artworkUrl": null
            }
          ]
        }
        """#

        let bridge = SafariTabBridge(
            isSafariRunning: { true },
            scriptRunner: { _, _ in
                SafariScriptResult(exitCode: 0, stdout: jxaJSON, stderr: "")
            }
        )

        let tabBox = StreamBox<[BrowserTab]>()
        let statusBox = StreamBox<SafariBridgeStatus>()

        let tabsStream = bridge.tabUpdates()
        let statusStream = bridge.safariStatusUpdates()

        let t1 = Task {
            for await tabs in tabsStream {
                await tabBox.append(tabs)
            }
        }
        let t2 = Task {
            for await status in statusStream {
                await statusBox.append(status)
            }
        }
        defer {
            t1.cancel()
            t2.cancel()
        }

        try bridge.start()

        let receivedTabs = await waitUntilCondition {
            let latest = await tabBox.latest ?? []
            let status = await statusBox.latest
            return latest.count == 2 && status == .connected(tabCount: 2)
        }
        #expect(receivedTabs)

        let tabs = await tabBox.latest ?? []
        #expect(tabs[0].clientId == SafariTabBridge.clientId)
        #expect(tabs[0].browserName == "Safari")
        #expect(tabs[0].tabId == 1001001)
        #expect(tabs[0].supportsPlaybackControls == true)
        #expect(tabs[0].supportsSeekControls == true)
        #expect(abs(tabs[0].gain - 0.45) < 0.001)

        #expect(tabs[1].tabId == 1001002)
        #expect(tabs[1].captureState == .active)
        #expect(tabs[1].supportsPlaybackControls == true)
        #expect(tabs[1].supportsSeekControls == false)
        #expect(abs(tabs[1].gain - 1.4) < 0.001)

        bridge.stop()
    }

    @Test("Classifies JavaScript/Automation permission states and inactive Safari")
    func permissionClassificationAndInactive() async throws {
        let nextMode = LockValue(initial: SafariScriptResult(exitCode: 0, stdout: #"{"status":"needsJavaScriptPermission","tabs":[]}"#, stderr: ""))
        let isRunning = LockValue(initial: true)

        let bridge = SafariTabBridge(
            isSafariRunning: { isRunning.get() },
            scriptRunner: { _, _ in nextMode.get() }
        )

        let statusBox = StreamBox<SafariBridgeStatus>()
        let stream = bridge.safariStatusUpdates()
        let task = Task {
            for await status in stream {
                await statusBox.append(status)
            }
        }
        defer { task.cancel() }

        try bridge.start()

        let sawJS = await waitUntilCondition {
            await statusBox.latest == .needsJavaScriptPermission
        }
        #expect(sawJS)

        nextMode.set(SafariScriptResult(exitCode: 1, stdout: "", stderr: "execution error: Not authorized to send Apple events to Safari. (-1743)"))
        bridge.requestSync()
        let sawAuto = await waitUntilCondition {
            await statusBox.latest == .needsAutomationPermission
        }
        #expect(sawAuto)

        isRunning.set(false)
        bridge.requestSync()
        let sawInactive = await waitUntilCondition {
            await statusBox.latest == .inactive
        }
        #expect(sawInactive)

        bridge.stop()
    }

    @Test("Optimistic commands clamp bounds and dispatch structured payloads")
    func commandsClampAndDispatch() async throws {
        let recordedPayloads = LockValue<[String]>(initial: [])
        let initialJSON = #"{"status":"ok","tabs":[{"tabId":555,"windowId":7,"tabIndex":1,"title":"YT","url":"https://www.youtube.com/watch?v=1","audible":true,"gain":1.0,"muted":false,"captureState":"idle","isPlaying":true,"hasMedia":true,"currentTime":25.0,"duration":500.0}]}"#

        let bridge = SafariTabBridge(
            isSafariRunning: { true },
            scriptRunner: { _, payloadJSON in
                recordedPayloads.withLock { $0.append(payloadJSON) }
                return SafariScriptResult(exitCode: 0, stdout: initialJSON, stderr: "")
            }
        )

        let tabBox = StreamBox<[BrowserTab]>()
        let stream = bridge.tabUpdates()
        let task = Task {
            for await tabs in stream {
                await tabBox.append(tabs)
            }
        }
        defer { task.cancel() }

        try bridge.start()
        let ready = await waitUntilCondition {
            (await tabBox.latest ?? []).count == 1
        }
        #expect(ready)

        bridge.setTabVolume(clientId: SafariTabBridge.clientId, tabId: 555, gain: 9.0)
        bridge.seekTab(clientId: SafariTabBridge.clientId, tabId: 555, deltaSeconds: 999.0)
        bridge.toggleTabPlayPause(clientId: SafariTabBridge.clientId, tabId: 555)
        bridge.focusTab(clientId: SafariTabBridge.clientId, tabId: 555)

        let dispatched = await waitUntilCondition {
            let items = recordedPayloads.get()
            return items.contains { $0.contains(#""action":"setVolume""#) && $0.contains(#""gain":2"#) } &&
                items.contains { $0.contains(#""action":"seekBy""#) && $0.contains(#""deltaSeconds":300"#) } &&
                items.contains { $0.contains(#""action":"togglePlayPause""#) } &&
                items.contains { $0.contains(#""action":"focusTab""#) }
        }
        #expect(dispatched)

        bridge.stop()
    }

    @Test("CompositeBridgeService merges tabs and routes commands exclusively by clientId")
    func compositeBridgeMergingAndRouting() async throws {
        let chromeTab = BrowserTab(
            clientId: "chrome-1",
            browserName: "Chrome",
            tabId: 10,
            windowId: 1,
            title: "Chrome Tab",
            url: "https://youtube.com",
            audible: true
        )
        let safariTab = BrowserTab(
            clientId: SafariTabBridge.clientId,
            browserName: SafariTabBridge.browserName,
            tabId: 1001001,
            windowId: 2,
            title: "Safari Tab",
            url: "https://youtube.com",
            audible: true
        )

        let wsMock = MockBridgeService(
            initialTabs: [chromeTab],
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )
        let safariMock = MockBridgeService(
            initialTabs: [safariTab],
            initialSafariStatus: .connected(tabCount: 1)
        )

        let composite = CompositeBridgeService(websocketBridge: wsMock, safariBridge: safariMock)

        let mergedBox = StreamBox<[BrowserTab]>()
        let statusBox = StreamBox<SafariBridgeStatus>()
        let t1 = Task {
            for await tabs in composite.tabUpdates() {
                await mergedBox.append(tabs)
            }
        }
        let t2 = Task {
            for await status in composite.safariStatusUpdates() {
                await statusBox.append(status)
            }
        }
        defer {
            t1.cancel()
            t2.cancel()
        }

        try composite.start()

        let merged = await waitUntilCondition {
            let latestTabs = await mergedBox.latest ?? []
            let latestStatus = await statusBox.latest
            return latestTabs.count == 2 && latestStatus == .connected(tabCount: 1)
        }
        #expect(merged)

        composite.setTabVolume(clientId: "chrome-1", tabId: 10, gain: 0.4)
        composite.setTabVolume(clientId: SafariTabBridge.clientId, tabId: 1001001, gain: 1.5)
        composite.toggleTabPlayPause(clientId: SafariTabBridge.clientId, tabId: 1001001)
        composite.requestSync()

        #expect(wsMock.recordedActions.count == 1)
        #expect(wsMock.recordedActions[0].clientId == "chrome-1")
        #expect(safariMock.recordedActions.count == 2)
        #expect(safariMock.recordedActions.allSatisfy { $0.clientId == SafariTabBridge.clientId })
        #expect(wsMock.requestSyncCount == 1)
        #expect(safariMock.requestSyncCount == 1)

        composite.stop()
    }

    @Test("CompositeBridgeService resets isStarted when start() throws so restart works")
    func compositeBridgeResetsOnThrow() throws {
        enum Boom: Error { case fail }
        final class ThrowingBridge: BridgeServiceProtocol, @unchecked Sendable {
            var shouldThrow = true
            func start() throws {
                if shouldThrow { throw Boom.fail }
            }
            func stop() {}
            func setTabVolume(clientId: String, tabId: Int, gain: Float) {}
            func setTabMuted(clientId: String, tabId: Int, muted: Bool) {}
            func resetTab(clientId: String, tabId: Int) {}
            func toggleTabPlayPause(clientId: String, tabId: Int) {}
            func seekTab(clientId: String, tabId: Int, deltaSeconds: Double) {}
            func focusTab(clientId: String, tabId: Int) {}
            func requestSync() {}
            func tabUpdates() -> AsyncStream<[BrowserTab]> { AsyncStream { $0.yield([]) } }
            func connectionStateUpdates() -> AsyncStream<BridgeConnectionState> { AsyncStream { $0.yield(.stopped) } }
        }

        let ws = ThrowingBridge()
        let safariMock = MockBridgeService(initialTabs: [], initialSafariStatus: .inactive)
        let composite = CompositeBridgeService(websocketBridge: ws, safariBridge: safariMock)

        #expect(throws: Boom.self) {
            try composite.start()
        }

        ws.shouldThrow = false
        try composite.start()
        composite.stop()
    }

    @Test("SafariTabBridge deduplicates colliding tabId entries across polls without crashing")
    func deduplicatesCollidingTabIds() async throws {
        let duplicateJSON = #"""
        {
          "status": "ok",
          "tabs": [
            {"tabId": 777, "windowId": 1, "tabIndex": 1, "title": "First", "url": "https://a.example", "audible": true, "gain": 0.5, "muted": false, "captureState": "idle"},
            {"tabId": 777, "windowId": 1, "tabIndex": 2, "title": "Duplicate", "url": "https://b.example", "audible": true, "gain": 0.9, "muted": false, "captureState": "idle"}
          ]
        }
        """#

        let bridge = SafariTabBridge(
            isSafariRunning: { true },
            scriptRunner: { _, _ in SafariScriptResult(exitCode: 0, stdout: duplicateJSON, stderr: "") }
        )

        let tabBox = StreamBox<[BrowserTab]>()
        let stream = bridge.tabUpdates()
        let task = Task {
            for await tabs in stream {
                await tabBox.append(tabs)
            }
        }
        defer { task.cancel() }

        try bridge.start()
        let gotFirst = await waitUntilCondition {
            (await tabBox.latest ?? []).count == 1
        }
        #expect(gotFirst)

        // Second poll exercises updateConnectedTabs merge path across duplicate JSON payloads.
        bridge.setTabVolume(clientId: SafariTabBridge.clientId, tabId: 777, gain: 0.7)
        bridge.requestSync()
        let stayedUnique = await waitUntilCondition {
            let tabs = await tabBox.latest ?? []
            return tabs.count == 1 && tabs[0].title == "First"
        }
        #expect(stayedUnique)
        bridge.stop()
    }

    @Test("SafariTabBridge JXA always uses Safari.doJavaScript and avoids lowercase doJavascript")
    func jxaUsesProperCamelCaseDoJavaScript() {
        let script = SafariTabBridge.embeddedJxaScriptForTesting
        #expect(script.contains("Safari.doJavaScript("))
        #expect(!script.contains("doJavascript"))
    }

    @Test("SafariTabBridge gates idle scheduled polls via shouldPollSafari and updates from single-tab command payload")
    func gatesIdlePollsAndHandlesSingleTabCommandResult() async throws {
        let allowPoll = LockValue(initial: false)
        let pollCalls = LockValue(initial: 0)
        let commandCalls = LockValue(initial: 0)

        let bridge = SafariTabBridge(
            isSafariRunning: { true },
            shouldPollSafari: { allowPoll.get() },
            scriptRunner: { _, payloadJSON in
                if payloadJSON.contains(#""action":"poll""#) {
                    pollCalls.withLock { $0 += 1 }
                    if allowPoll.get() {
                        return SafariScriptResult(
                            exitCode: 0,
                            stdout: #"{"status":"ok","tabs":[{"tabId":901,"windowId":1,"tabIndex":1,"title":"Clip","url":"https://www.youtube.com/watch?v=901","audible":true,"gain":1.0,"muted":false,"captureState":"idle","isPlaying":true,"hasMedia":true}]}"#,
                            stderr: ""
                        )
                    }
                    return SafariScriptResult(exitCode: 0, stdout: #"{"status":"ok","tabs":[]}"#, stderr: "")
                }
                commandCalls.withLock { $0 += 1 }
                return SafariScriptResult(
                    exitCode: 0,
                    stdout: #"{"status":"ok","tab":{"tabId":901,"windowId":1,"tabIndex":1,"title":"Clip","url":"https://www.youtube.com/watch?v=901","audible":false,"gain":1.0,"muted":true,"captureState":"idle","isPlaying":false,"hasMedia":true}}"#,
                    stderr: ""
                )
            }
        )

        let tabBox = StreamBox<[BrowserTab]>()
        let stream = bridge.tabUpdates()
        let task = Task {
            for await tabs in stream {
                await tabBox.append(tabs)
            }
        }
        defer { task.cancel() }

        try bridge.start()
        let initialDone = await waitUntilCondition { pollCalls.get() == 1 }
        #expect(initialDone)

        // With shouldPollSafari == false and no cached tabs, scheduled polls must be skipped completely.
        bridge.triggerScheduledPollForTesting()
        #expect(pollCalls.get() == 1)

        // Enabling Safari activity or requesting sync probes Safari immediately.
        allowPoll.set(true)
        bridge.triggerScheduledPollForTesting()
        let gotTab = await waitUntilCondition { (await tabBox.latest ?? []).count == 1 }
        #expect(gotTab)
        #expect(pollCalls.get() == 2)

        // Command responses containing `tab` update state directly without a follow-up poll.
        let pollsBeforeCommand = pollCalls.get()
        bridge.setTabMuted(clientId: SafariTabBridge.clientId, tabId: 901, muted: true)
        let commandFinished = await waitUntilCondition {
            let latest = await tabBox.latest
            return commandCalls.get() == 1 && latest?.first?.isMuted == true
        }
        #expect(commandFinished)
        #expect(pollCalls.get() == pollsBeforeCommand)

        bridge.stop()
    }

    @Test("SafariTabBridge hides page globals behind Symbol.for and parses supportsBoost + cleanTitle")
    func symbolIsolationSupportsBoostAndCleanTitle() async throws {
        let script = SafariTabBridge.embeddedJxaScriptForTesting
        #expect(script.contains(#"Symbol.for("com.mysound.bridge.v1")"#))
        #expect(script.contains(#"Symbol.for("com.mysound.state.v1")"#))
        #expect(script.contains("Object.defineProperty("))
        #expect(!script.contains("window.__mySound"))

        let bridge = SafariTabBridge(
            isSafariRunning: { true },
            shouldPollSafari: { true },
            scriptRunner: { _, _ in
                SafariScriptResult(
                    exitCode: 0,
                    stdout: """
                    {
                      "status": "ok",
                      "tabs": [
                        {
                          "tabId": 777,
                          "windowId": 1,
                          "tabIndex": 1,
                          "title": "(8) Amiga Mía - YouTube (Video Oficial)",
                          "url": "https://www.youtube.com/watch?v=abc",
                          "audible": true,
                          "gain": 1.0,
                          "muted": false,
                          "captureState": "idle",
                          "isPlaying": true,
                          "hasMedia": true,
                          "supportsBoost": false
                        }
                      ]
                    }
                    """,
                    stderr: ""
                )
            }
        )

        let tabBox = StreamBox<[BrowserTab]>()
        let stream = bridge.tabUpdates()
        let task = Task {
            for await tabs in stream {
                await tabBox.append(tabs)
            }
        }
        defer { task.cancel() }

        try bridge.start()
        let parsed = await waitUntilCondition { (await tabBox.latest ?? []).count == 1 }
        #expect(parsed)

        let tab = try #require(await tabBox.latest?.first)
        #expect(tab.supportsBoost == false)
        #expect(tab.title == "(8) Amiga Mía - YouTube (Video Oficial)")
        #expect(tab.cleanTitle == "Amiga Mía - YouTube (Video Oficial)")
        #expect(BrowserTab.stripNotificationPrefix(from: "   (12) Inbox - Gmail") == "Inbox - Gmail")

        // Calling setTabVolume > 1.0 on a CORS-blocked tab (supportsBoost == false) clamps cached & dispatched gain to 1.0
        bridge.setTabVolume(clientId: SafariTabBridge.clientId, tabId: 777, gain: 1.8)
        let stillCapped = await waitUntilCondition {
            guard let updated = await tabBox.latest?.first else { return false }
            return updated.gain <= 1.0
        }
        #expect(stillCapped)
        let latestGain = await tabBox.latest?.first?.gain ?? 99
        #expect(abs(latestGain - 1.0) < 0.001)

        bridge.stop()
    }
}

private final class LockValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(initial: T) {
        self.value = initial
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func withLock(_ body: (inout T) -> Void) {
        lock.lock()
        body(&value)
        lock.unlock()
    }
}
