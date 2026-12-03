import Foundation
import Network
import Testing
@testable import Bridge
@testable import MySoundCore

private enum BridgeTestError: Error {
    case timedOut
    case streamEnded
    case connectionClosed
    case invalidJSON
}

/// Minimal real `NWConnection` WebSocket client for end-to-end tests against `WebSocketBridgeServer`.
private final class TestWebSocketClient: @unchecked Sendable {
    private struct ConnectWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        let timeoutTask: Task<Void, Never>
    }

    private struct FrameWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Data, Error>
        let timeoutTask: Task<Void, Never>
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.mysound.bridge.testclient")
    private let lock = NSLock()

    private var connectWaiter: ConnectWaiter?
    private var bufferedFrames: [Data] = []
    private var frameWaiters: [FrameWaiter] = []
    private var cancelledIDs: Set<UUID> = []
    private var isClosed = false

    init(
        port: UInt16,
        origin: String? = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        extraHeaders: [(String, String)] = []
    ) {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        var headers = extraHeaders
        if let origin {
            headers.insert(("Origin", origin), at: 0)
        }
        if !headers.isEmpty {
            wsOptions.setAdditionalHeaders(headers)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        let endpoint = NWEndpoint.url(URL(string: "ws://127.0.0.1:\(port)")!)
        self.connection = NWConnection(to: endpoint, using: parameters)
    }

    deinit {
        cancel()
    }

    func connect(timeout: Duration = .seconds(5)) async throws {
        let connectID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                beginConnect(id: connectID, timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            resolveConnect(id: connectID, result: .failure(CancellationError()))
        }
    }

    func send(_ message: ClientMessage) async throws {
        let data = try JSONEncoder().encode(message)
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                contentContext: context,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }

    func receiveNextFrame(timeout: Duration = .seconds(5)) async throws -> Data {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                beginFrameWaiter(id: waiterID, timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            resolveFrameWaiter(id: waiterID, result: .failure(CancellationError()))
        }
    }

    func receiveServerMessage(timeout: Duration = .seconds(5)) async throws -> ServerMessage {
        let data = try await receiveNextFrame(timeout: timeout)
        return try JSONDecoder().decode(ServerMessage.self, from: data)
    }

    func cancel() {
        closeAll(with: BridgeTestError.connectionClosed)
        connection.cancel()
    }

    // MARK: - Synchronized State Helpers

    private func beginConnect(
        id: UUID,
        timeout: Duration,
        continuation: CheckedContinuation<Void, Error>
    ) {
        lock.lock()
        if cancelledIDs.remove(id) != nil {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        if isClosed {
            lock.unlock()
            continuation.resume(throwing: BridgeTestError.connectionClosed)
            return
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resolveConnect(id: id, result: .failure(BridgeTestError.timedOut))
        }
        connectWaiter = ConnectWaiter(id: id, continuation: continuation, timeoutTask: timeoutTask)
        connection.stateUpdateHandler = { [weak self, id] state in
            self?.handleConnectionState(state, connectID: id)
        }
        connection.start(queue: queue)
        lock.unlock()
    }

    private func handleConnectionState(_ state: NWConnection.State, connectID: UUID) {
        switch state {
        case .ready:
            resolveConnect(id: connectID, result: .success(()))
            receiveNext()
        case let .failed(error):
            resolveConnect(id: connectID, result: .failure(error))
            closeAll(with: error)
        case .cancelled:
            resolveConnect(id: connectID, result: .failure(BridgeTestError.connectionClosed))
            closeAll(with: BridgeTestError.connectionClosed)
        case .setup, .waiting, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func resolveConnect(id: UUID, result: Result<Void, Error>) {
        lock.lock()
        guard let waiter = connectWaiter, waiter.id == id else {
            if case let .failure(error) = result, error is CancellationError {
                cancelledIDs.insert(id)
            }
            lock.unlock()
            return
        }
        connectWaiter = nil
        lock.unlock()

        waiter.timeoutTask.cancel()
        waiter.continuation.resume(with: result)
    }

    private func beginFrameWaiter(
        id: UUID,
        timeout: Duration,
        continuation: CheckedContinuation<Data, Error>
    ) {
        lock.lock()
        if cancelledIDs.remove(id) != nil {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        if !bufferedFrames.isEmpty {
            let next = bufferedFrames.removeFirst()
            lock.unlock()
            continuation.resume(returning: next)
            return
        }
        if isClosed {
            lock.unlock()
            continuation.resume(throwing: BridgeTestError.connectionClosed)
            return
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resolveFrameWaiter(id: id, result: .failure(BridgeTestError.timedOut))
        }
        frameWaiters.append(FrameWaiter(id: id, continuation: continuation, timeoutTask: timeoutTask))
        lock.unlock()
    }

    private func resolveFrameWaiter(id: UUID, result: Result<Data, Error>) {
        lock.lock()
        guard let index = frameWaiters.firstIndex(where: { $0.id == id }) else {
            if case let .failure(error) = result, error is CancellationError {
                cancelledIDs.insert(id)
            }
            lock.unlock()
            return
        }
        let waiter = frameWaiters.remove(at: index)
        lock.unlock()

        waiter.timeoutTask.cancel()
        waiter.continuation.resume(with: result)
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, isComplete, error in
            guard let self else { return }
            if let error {
                self.closeAll(with: error)
                return
            }

            let wsMetadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if wsMetadata?.opcode == .close || (content == nil && isComplete && wsMetadata == nil) {
                self.closeAll(with: BridgeTestError.connectionClosed)
                return
            }

            if wsMetadata?.opcode == .text, let data = content {
                self.enqueueFrame(data)
            }

            if !self.closedFlag() {
                self.receiveNext()
            }
        }
    }

    private func enqueueFrame(_ data: Data) {
        lock.lock()
        if !frameWaiters.isEmpty {
            let waiter = frameWaiters.removeFirst()
            lock.unlock()
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: data)
            return
        }
        bufferedFrames.append(data)
        lock.unlock()
    }

    private func closedFlag() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosed
    }

    private func closeAll(with error: Error) {
        lock.lock()
        isClosed = true
        let pendingConnect = connectWaiter
        connectWaiter = nil
        let pendingFrames = frameWaiters
        frameWaiters.removeAll()
        lock.unlock()

        if let pendingConnect {
            pendingConnect.timeoutTask.cancel()
            pendingConnect.continuation.resume(throwing: error)
        }
        for waiter in pendingFrames {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }
}

private func waitForValue<T: Sendable>(
    in stream: AsyncStream<T>,
    timeout: Duration = .seconds(5),
    matching predicate: @escaping @Sendable (T) -> Bool
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            for await value in stream {
                if predicate(value) {
                    return value
                }
            }
            throw BridgeTestError.streamEnded
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw BridgeTestError.timedOut
        }
        guard let result = try await group.next() else {
            throw BridgeTestError.streamEnded
        }
        group.cancelAll()
        return result
    }
}

@Suite("WebSocketBridgeServer & MockBridgeService")
struct WebSocketBridgeServerTests {
    @Test("Full round-trip handshake, tab updates, volume/mute commands, and disconnect cleanup")
    func fullWebSocketRoundTrip() async throws {
        let server = WebSocketBridgeServer(port: 0)
        defer { server.stop() }

        try server.start()

        let listeningState = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening = state { return true }
            return false
        }
        guard case let .listening(boundPort, initialClients) = listeningState else {
            Issue.record("Expected listening state, got \(listeningState)")
            return
        }
        #expect(boundPort > 0)
        #expect(initialClients == 0)
        #expect(server.actualPort == boundPort)

        let client = TestWebSocketClient(port: boundPort)
        defer { client.cancel() }
        try await client.connect()

        let clientId = "chrome-client-1"
        try await client.send(.hello(version: 1, clientId: clientId, browserName: "Chrome"))

        let welcome = try await client.receiveServerMessage()
        #expect(welcome == .welcome(version: 1, serverName: "My-Sound"))

        let syncRequest = try await client.receiveServerMessage()
        #expect(syncRequest == .requestSync)

        let connectedState = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening(_, 1) = state { return true }
            return false
        }
        #expect(connectedState == .listening(port: boundPort, connectedClients: 1))

        let wireTab = WireTab(
            tabId: 123,
            windowId: 1,
            title: "YouTube - Lo-Fi Beats",
            url: "https://www.youtube.com/watch?v=123",
            favIconUrl: "https://www.youtube.com/favicon.ico",
            audible: true,
            gain: 1.0,
            muted: false,
            captureState: .idle,
            errorMessage: nil
        )
        try await client.send(.tabsUpdate(clientId: clientId, tabs: [wireTab]))

        let emittedTabs = try await waitForValue(in: server.tabUpdates()) { tabs in
            tabs.count == 1 && tabs.first?.tabId == 123
        }
        #expect(emittedTabs == [wireTab.toBrowserTab(clientId: clientId, browserName: "Chrome")])

        server.setTabVolume(clientId: clientId, tabId: 123, gain: 0.4)
        server.setTabMuted(clientId: clientId, tabId: 123, muted: true)

        let volumeData = try await client.receiveNextFrame()
        let volumeJSON = try JSONSerialization.jsonObject(with: volumeData) as? [String: Any]
        #expect(volumeJSON?["action"] as? String == "setVolume")
        #expect(volumeJSON?["tabId"] as? Int == 123)
        #expect(abs(((volumeJSON?["gain"] as? Double) ?? -1.0) - 0.4) < 0.001)
        #expect(try JSONDecoder().decode(ServerMessage.self, from: volumeData) == .setVolume(tabId: 123, gain: 0.4))

        let muteData = try await client.receiveNextFrame()
        let muteJSON = try JSONSerialization.jsonObject(with: muteData) as? [String: Any]
        #expect(muteJSON?["action"] as? String == "setMute")
        #expect(muteJSON?["tabId"] as? Int == 123)
        #expect(muteJSON?["muted"] as? Bool == true)
        #expect(try JSONDecoder().decode(ServerMessage.self, from: muteData) == .setMute(tabId: 123, muted: true))

        let optimisticTabs = try await waitForValue(in: server.tabUpdates()) { tabs in
            guard let tab = tabs.first else { return false }
            return abs(tab.gain - 0.4) < 0.001 && tab.isMuted
        }
        #expect(optimisticTabs.count == 1)

        server.toggleTabPlayPause(clientId: clientId, tabId: 123)
        server.seekTab(clientId: clientId, tabId: 123, deltaSeconds: 10.0)
        server.focusTab(clientId: clientId, tabId: 123)

        #expect(try await client.receiveServerMessage() == .togglePlayPause(tabId: 123))
        #expect(try await client.receiveServerMessage() == .seekBy(tabId: 123, deltaSeconds: 10.0))
        #expect(try await client.receiveServerMessage() == .focusTab(tabId: 123))

        client.cancel()

        let clearedTabs = try await waitForValue(in: server.tabUpdates()) { $0.isEmpty }
        #expect(clearedTabs.isEmpty)

        let disconnectedState = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening(_, 0) = state { return true }
            return false
        }
        #expect(disconnectedState == .listening(port: boundPort, connectedClients: 0))
    }

    @Test("Multi-client sorting, tabState incremental updates, resetTab, and hello replacement")
    func multiClientSortAndReplacement() async throws {
        let server = WebSocketBridgeServer(port: 0)
        defer { server.stop() }
        try server.start()

        guard case let .listening(port, _) = try await waitForValue(in: server.connectionStateUpdates(), matching: {
            if case .listening = $0 { return true }
            return false
        }) else {
            Issue.record("Server did not start listening")
            return
        }

        let clientA = TestWebSocketClient(port: port)
        let clientB = TestWebSocketClient(port: port)
        let clientAReplacement = TestWebSocketClient(port: port)
        defer {
            clientA.cancel()
            clientB.cancel()
            clientAReplacement.cancel()
        }

        try await clientA.connect()
        try await clientB.connect()

        try await clientA.send(.hello(version: 1, clientId: "edge-1", browserName: "Edge"))
        _ = try await clientA.receiveServerMessage()
        _ = try await clientA.receiveServerMessage()

        try await clientB.send(.hello(version: 1, clientId: "brave-1", browserName: "Brave"))
        _ = try await clientB.receiveServerMessage()
        _ = try await clientB.receiveServerMessage()

        try await clientA.send(.tabsUpdate(
            clientId: "edge-1",
            tabs: [
                WireTab(tabId: 20, windowId: 2, title: "Edge Tab 2", audible: true),
                WireTab(tabId: 10, windowId: nil, title: "Edge Tab 1", audible: true)
            ]
        ))
        try await clientB.send(.tabsUpdate(
            clientId: "brave-1",
            tabs: [
                WireTab(tabId: 30, windowId: 1, title: "Brave Tab", audible: true)
            ]
        ))

        let mergedTabs = try await waitForValue(in: server.tabUpdates()) { $0.count == 3 }
        #expect(mergedTabs.map(\.id) == ["brave-1:30", "edge-1:10", "edge-1:20"])

        try await clientB.send(.tabState(
            clientId: "brave-1",
            tabId: 30,
            gain: 1.5,
            muted: false,
            captureState: .active,
            errorMessage: nil
        ))
        let updatedTabs = try await waitForValue(in: server.tabUpdates()) { tabs in
            tabs.first(where: { $0.id == "brave-1:30" })?.captureState == .active
        }
        let braveTab = try #require(updatedTabs.first(where: { $0.id == "brave-1:30" }))
        #expect(abs(braveTab.gain - 1.5) < 0.001)

        server.resetTab(clientId: "brave-1", tabId: 30)
        let resetMessage = try await clientB.receiveServerMessage()
        #expect(resetMessage == .resetTab(tabId: 30))

        try await clientAReplacement.connect()
        try await clientAReplacement.send(.hello(version: 1, clientId: "edge-1", browserName: "Edge"))
        #expect(try await clientAReplacement.receiveServerMessage() == .welcome(version: 1, serverName: "My-Sound"))
        #expect(try await clientAReplacement.receiveServerMessage() == .requestSync)

        let postReplaceState = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening(_, 2) = state { return true }
            return false
        }
        #expect(postReplaceState == .listening(port: port, connectedClients: 2))

        server.requestSync()
        #expect(try await clientB.receiveServerMessage() == .requestSync)
        #expect(try await clientAReplacement.receiveServerMessage() == .requestSync)
    }

    @Test("Start idempotency, stop cleanup, and clean restart")
    func startStopRestartLifecycle() async throws {
        let server = WebSocketBridgeServer(port: 0)
        defer { server.stop() }

        try server.start()
        try server.start()

        let firstListening = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening = state { return true }
            return false
        }
        guard case let .listening(port1, 0) = firstListening else {
            Issue.record("Expected listening state, got \(firstListening)")
            return
        }
        #expect(server.actualPort == port1)

        server.stop()
        #expect(server.actualPort == nil)
        let stoppedState = try await waitForValue(in: server.connectionStateUpdates()) { $0 == .stopped }
        #expect(stoppedState == .stopped)

        try server.start()
        let restarted = try await waitForValue(in: server.connectionStateUpdates()) { state in
            if case .listening = state { return true }
            return false
        }
        if case let .listening(port2, 0) = restarted {
            #expect(port2 > 0)
        } else {
            Issue.record("Expected restarted listening state, got \(restarted)")
        }
    }

    @Test("MockBridgeService records actions and emits optimistic tab updates")
    func mockBridgeServiceBehavior() async throws {
        let initialTab = BrowserTab(
            clientId: "mock-client",
            browserName: "Chrome",
            tabId: 42,
            windowId: 1,
            title: "Spotify Web Player",
            audible: true
        )
        let mock = MockBridgeService(
            initialTabs: [initialTab],
            initialConnectionState: .listening(port: 48921, connectedClients: 1)
        )

        let startTabs = try await waitForValue(in: mock.tabUpdates()) { $0.count == 1 }
        #expect(startTabs == [initialTab])

        mock.setTabVolume(clientId: "mock-client", tabId: 42, gain: 3.0)
        mock.setTabMuted(clientId: "mock-client", tabId: 42, muted: true)
        mock.resetTab(clientId: "mock-client", tabId: 42)
        mock.setSimulatedConnectionState(.listening(port: 48921, connectedClients: 2))

        #expect(mock.recordedActions == [
            MockBridgeService.RecordedAction(clientId: "mock-client", action: "setVolume", tabId: 42, gain: 2.0, muted: nil),
            MockBridgeService.RecordedAction(clientId: "mock-client", action: "setMute", tabId: 42, gain: nil, muted: true),
            MockBridgeService.RecordedAction(clientId: "mock-client", action: "resetTab", tabId: 42, gain: nil, muted: nil)
        ])

        let finalTabs = try await waitForValue(in: mock.tabUpdates()) { tabs in
            tabs.first?.gain == 1.0 && tabs.first?.isMuted == false
        }
        #expect(finalTabs.count == 1)

        let connState = try await waitForValue(in: mock.connectionStateUpdates()) {
            $0 == .listening(port: 48921, connectedClients: 2)
        }
        #expect(connState == .listening(port: 48921, connectedClients: 2))

        let newTab = BrowserTab(clientId: "mock-client", browserName: "Chrome", tabId: 99, title: "Twitch", audible: true)
        mock.setSimulatedTabs([newTab])
        let replacedTabs = try await waitForValue(in: mock.tabUpdates()) { $0 == [newTab] }
        #expect(replacedTabs == [newTab])

        mock.stop()
        let stoppedTabs = try await waitForValue(in: mock.tabUpdates()) { $0.isEmpty }
        #expect(stoppedTabs.isEmpty)
        let stoppedConn = try await waitForValue(in: mock.connectionStateUpdates()) { $0 == .stopped }
        #expect(stoppedConn == .stopped)
    }

    @Test("Rejects unauthorized WebSocket origins (CSWSH) and caps excessive tab payloads")
    func securityOriginAndTabCap() async throws {
        #expect(WebSocketBridgeServer.isAllowedOrigin("chrome-extension://abcdefghijklmnopabcdefghijklmnop"))
        #expect(!WebSocketBridgeServer.isAllowedOrigin("https://evil.example"))
        #expect(!WebSocketBridgeServer.isAllowedOrigin("http://localhost:3000"))
        #expect(!WebSocketBridgeServer.isAllowedOrigin("chrome-extension://bad/path"))
        #expect(!WebSocketBridgeServer.isAllowedOrigin(nil))

        let server = WebSocketBridgeServer(port: 0)
        defer { server.stop() }
        try server.start()

        guard case let .listening(port, _) = try await waitForValue(in: server.connectionStateUpdates(), matching: {
            if case .listening = $0 { return true }
            return false
        }) else {
            Issue.record("Server failed to listen")
            return
        }

        // 1. Disallowed web Origin must be rejected
        let evilClient = TestWebSocketClient(port: port, origin: "https://evil.example")
        defer { evilClient.cancel() }
        var evilConnected = false
        do {
            try await evilClient.connect(timeout: .seconds(2))
            evilConnected = true
        } catch {
            evilConnected = false
        }
        #expect(!evilConnected)

        // 2. Missing Origin header must be rejected
        let noOriginClient = TestWebSocketClient(port: port, origin: nil)
        defer { noOriginClient.cancel() }
        var noOriginConnected = false
        do {
            try await noOriginClient.connect(timeout: .seconds(2))
            noOriginConnected = true
        } catch {
            noOriginConnected = false
        }
        #expect(!noOriginConnected)

        // 3. Legitimate extension Origin connects and tabsUpdate > 200 is capped
        let validClient = TestWebSocketClient(port: port)
        defer { validClient.cancel() }
        try await validClient.connect()
        try await validClient.send(.hello(version: 1, clientId: "ext-cap-test", browserName: "Chrome"))
        _ = try await validClient.receiveServerMessage()
        _ = try await validClient.receiveServerMessage()

        let oversizedTabs = (1...250).map { id in
            WireTab(tabId: id, windowId: 1, title: "Tab \(id)", audible: true)
        }
        try await validClient.send(.tabsUpdate(clientId: "ext-cap-test", tabs: oversizedTabs))

        let cappedTabs = try await waitForValue(in: server.tabUpdates()) { !$0.isEmpty }
        #expect(cappedTabs.count == 200)

        // 4. tabsUpdate sent before hello must be ignored (no lazy duplicate clientId)
        let noHelloClient = TestWebSocketClient(port: port)
        defer { noHelloClient.cancel() }
        try await noHelloClient.connect()
        try await noHelloClient.send(.tabsUpdate(
            clientId: "ext-cap-test",
            tabs: [WireTab(tabId: 999, windowId: 1, title: "Spoof", audible: true)]
        ))
        try await Task.sleep(for: .milliseconds(100))
        let stillValidClientTabs = try await waitForValue(in: server.tabUpdates()) { !$0.isEmpty }
        #expect(!stillValidClientTabs.contains(where: { $0.tabId == 999 }))

        // 5. Invalid hello version closes session cleanly
        let badVersionClient = TestWebSocketClient(port: port)
        defer { badVersionClient.cancel() }
        try await badVersionClient.connect()
        try await badVersionClient.send(.hello(version: 99, clientId: "bad-ver", browserName: "Chrome"))
        var receivedClose = false
        do {
            _ = try await badVersionClient.receiveServerMessage(timeout: .seconds(2))
        } catch {
            receivedClose = true
        }
        #expect(receivedClose)
    }

    @Test("TOFU extension pinning locks first extension ID, blocks second, and allows rotation after reset")
    func tofuExtensionPinningAndReset() async throws {
        let defaultsKey = "mysound.test.pinned.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: defaultsKey) }

        let server = WebSocketBridgeServer(
            port: 0,
            allowedOriginSchemes: ["chrome-extension"],
            allowedExtensionIDs: nil,
            pinFirstExtensionOrigin: true,
            pinnedOriginsDefaultsKey: defaultsKey,
            authToken: nil
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(port, _) = try await waitForValue(in: server.connectionStateUpdates(), matching: {
            if case .listening = $0 { return true }
            return false
        }) else {
            Issue.record("Server failed to listen")
            return
        }

        let originA = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let originB = "chrome-extension://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        // First extension pins cleanly
        let clientA1 = TestWebSocketClient(port: port, origin: originA)
        defer { clientA1.cancel() }
        try await clientA1.connect()
        try await clientA1.send(.hello(version: 1, clientId: "ext-a", browserName: "Chrome"))
        let welcomeA = try await clientA1.receiveServerMessage()
        guard case .welcome = welcomeA else {
            Issue.record("Expected welcome for first pinned extension, got \(welcomeA)")
            return
        }
        clientA1.cancel()

        // Different extension ID is rejected while Ext A is pinned
        let clientB1 = TestWebSocketClient(port: port, origin: originB)
        defer { clientB1.cancel() }
        var rejectedB1 = false
        do {
            try await clientB1.connect(timeout: .seconds(2))
        } catch {
            rejectedB1 = true
        }
        #expect(rejectedB1)

        // Reset pinning lets Ext B become the pinned extension, locking out Ext A
        server.resetPinnedExtensions()
        let clientB2 = TestWebSocketClient(port: port, origin: originB)
        defer { clientB2.cancel() }
        try await clientB2.connect()
        try await clientB2.send(.hello(version: 1, clientId: "ext-b", browserName: "Brave"))
        let welcomeB = try await clientB2.receiveServerMessage()
        guard case .welcome = welcomeB else {
            Issue.record("Expected welcome for new pinned extension B, got \(welcomeB)")
            return
        }

        let clientA2 = TestWebSocketClient(port: port, origin: originA)
        defer { clientA2.cancel() }
        var rejectedA2 = false
        do {
            try await clientA2.connect(timeout: .seconds(2))
        } catch {
            rejectedA2 = true
        }
        #expect(rejectedA2)
    }

    @Test("WebSocket authToken enforces matching hello token and rejects mismatched X-MySound-Token header")
    func authTokenEnforcement() async throws {
        let server = WebSocketBridgeServer(
            port: 0,
            allowedOriginSchemes: ["chrome-extension"],
            allowedExtensionIDs: nil,
            pinFirstExtensionOrigin: false,
            authToken: "secret-local-token"
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(port, _) = try await waitForValue(in: server.connectionStateUpdates(), matching: {
            if case .listening = $0 { return true }
            return false
        }) else {
            Issue.record("Server failed to listen")
            return
        }

        // 1. Wrong upgrade header token fails HTTP upgrade
        let wrongHeaderClient = TestWebSocketClient(
            port: port,
            extraHeaders: [("X-MySound-Token", "wrong-token")]
        )
        defer { wrongHeaderClient.cancel() }
        var rejectedHeader = false
        do {
            try await wrongHeaderClient.connect(timeout: .seconds(2))
        } catch {
            rejectedHeader = true
        }
        #expect(rejectedHeader)

        // 2. No header + hello without token gets closed cleanly
        let missingHelloTokenClient = TestWebSocketClient(port: port)
        defer { missingHelloTokenClient.cancel() }
        try await missingHelloTokenClient.connect()
        try await missingHelloTokenClient.send(.hello(version: 1, clientId: "unauth", browserName: "Chrome"))
        var closedMissingToken = false
        do {
            _ = try await missingHelloTokenClient.receiveServerMessage(timeout: .seconds(2))
        } catch {
            closedMissingToken = true
        }
        #expect(closedMissingToken)

        // 3. Matching token in hello succeeds
        let helloTokenClient = TestWebSocketClient(port: port)
        defer { helloTokenClient.cancel() }
        try await helloTokenClient.connect()
        try await helloTokenClient.send(
            .hello(version: 1, clientId: "auth-hello", browserName: "Chrome", token: "secret-local-token")
        )
        let welcomeHello = try await helloTokenClient.receiveServerMessage()
        guard case .welcome = welcomeHello else {
            Issue.record("Expected welcome when hello carries valid token")
            return
        }

        // 4. Matching X-MySound-Token header still requires valid token in hello (defense in depth)
        let headerOnlyClient = TestWebSocketClient(
            port: port,
            extraHeaders: [("X-MySound-Token", "secret-local-token")]
        )
        defer { headerOnlyClient.cancel() }
        try await headerOnlyClient.connect()
        try await headerOnlyClient.send(
            .hello(version: 1, clientId: "auth-header-only", browserName: "Chrome")
        )
        var rejectedHeaderOnly = false
        do {
            _ = try await headerOnlyClient.receiveServerMessage(timeout: .seconds(2))
        } catch {
            rejectedHeaderOnly = true
        }
        #expect(rejectedHeaderOnly)

        // 5. Matching X-MySound-Token header + matching token in hello succeeds
        let headerAndHelloClient = TestWebSocketClient(
            port: port,
            extraHeaders: [("X-MySound-Token", "secret-local-token")]
        )
        defer { headerAndHelloClient.cancel() }
        try await headerAndHelloClient.connect()
        try await headerAndHelloClient.send(
            .hello(version: 1, clientId: "auth-both", browserName: "Chrome", token: "secret-local-token")
        )
        let welcomeBoth = try await headerAndHelloClient.receiveServerMessage()
        guard case .welcome = welcomeBoth else {
            Issue.record("Expected welcome when both upgrade header and hello carry valid token")
            return
        }
    }

    @Test("Combined TOFU pinning + authToken defers pinning and connectedClients until authenticated hello")
    func combinedTofuPinningAndAuthTokenEnforcement() async throws {
        let defaultsKey = "mysound.test.combo.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: defaultsKey) }

        let server = WebSocketBridgeServer(
            port: 0,
            allowedOriginSchemes: ["chrome-extension"],
            allowedExtensionIDs: nil,
            pinFirstExtensionOrigin: true,
            pinnedOriginsDefaultsKey: defaultsKey,
            authToken: "combo-secret"
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(port, _) = try await waitForValue(in: server.connectionStateUpdates(), matching: {
            if case .listening = $0 { return true }
            return false
        }) else {
            Issue.record("Server failed to listen")
            return
        }

        let originA = "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let originB = "chrome-extension://bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

        // 1. Pre-hello connection (even sending pong) must NOT pin Ext A and must keep connectedClients == 0
        let preHelloClient = TestWebSocketClient(port: port, origin: originA)
        defer { preHelloClient.cancel() }
        try await preHelloClient.connect()
        try await preHelloClient.send(.pong(timestamp: 1_700_000_000))
        try await Task.sleep(for: .milliseconds(80))
        let stateDuringPreHello = try await waitForValue(in: server.connectionStateUpdates()) {
            if case .listening = $0 { return true }
            return false
        }
        #expect(stateDuringPreHello == .listening(port: port, connectedClients: 0))

        // Failed hello from Ext B (wrong token) must not pin Ext B either
        let failedHelloB = TestWebSocketClient(port: port, origin: originB)
        defer { failedHelloB.cancel() }
        try await failedHelloB.connect()
        try await failedHelloB.send(.hello(version: 1, clientId: "bad-b", browserName: "Brave", token: "wrong"))
        var badClosed = false
        do {
            _ = try await failedHelloB.receiveServerMessage(timeout: .seconds(2))
        } catch {
            badClosed = true
        }
        #expect(badClosed)

        // 2. Authenticated hello from Ext A (without custom HTTP upgrade headers) pins Ext A and counts client = 1
        let authClientA = TestWebSocketClient(port: port, origin: originA)
        defer { authClientA.cancel() }
        try await authClientA.connect()
        try await authClientA.send(
            .hello(version: 1, clientId: "ext-a-auth", browserName: "Chrome", token: "combo-secret")
        )
        let welcomeA = try await authClientA.receiveServerMessage()
        guard case .welcome = welcomeA else {
            Issue.record("Expected welcome for authenticated Ext A")
            return
        }

        let activeState = try await waitForValue(in: server.connectionStateUpdates()) {
            $0 == .listening(port: port, connectedClients: 1)
        }
        #expect(activeState == .listening(port: port, connectedClients: 1))
        preHelloClient.cancel()

        // 3. Ext B is now rejected at upgrade even if it carries the valid authToken
        let blockedClientB = TestWebSocketClient(
            port: port,
            origin: originB,
            extraHeaders: [("X-MySound-Token", "combo-secret")]
        )
        defer { blockedClientB.cancel() }
        var blockedB = false
        do {
            try await blockedClientB.connect(timeout: .seconds(2))
        } catch {
            blockedB = true
        }
        #expect(blockedB)
    }
}
