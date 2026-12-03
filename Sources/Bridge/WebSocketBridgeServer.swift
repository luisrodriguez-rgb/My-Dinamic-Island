import Foundation
import MySoundCore
import Network

/// Local WebSocket bridge server listening exclusively on `127.0.0.1` for Chromium MV3 extension clients.
public final class WebSocketBridgeServer: BridgeServiceProtocol, @unchecked Sendable {
    private struct PendingUpgrade {
        let originHost: String
        let createdAt: Date
    }

    private struct ClientSession {
        let id: UUID
        let connection: NWConnection
        let connectedAt: Date = Date()
        var isTransportReady: Bool = false
        var isHandshakeComplete: Bool = false
        var originHost: String?
        var clientId: String?
        var browserName: String?
        var tabs: [Int: BrowserTab] = [:]
        var lastSeen: Date = Date()
        var lastPingSent: Date?
    }

    private enum ListenerSetupError: Error {
        case invalidPort(UInt16)
    }

    private static let heartbeatSweepIntervalSeconds = 10
    private static let pingIntervalSeconds: TimeInterval = 20
    private static let handshakeTimeoutSeconds: TimeInterval = 10
    private static let heartbeatTimeoutSeconds: TimeInterval = 65
    private static let supportedProtocolVersion = 1
    private static let maxWebSocketMessageSize = 256 * 1024
    private static let maxConnections = 16
    private static let maxTabsPerClient = 200

    private let requestedPort: UInt16
    private let allowedOriginSchemes: Set<String>
    private let explicitAllowedExtensionIDs: Set<String>?
    private let pinFirstExtensionOrigin: Bool
    private let pinnedOriginsDefaultsKey: String?
    private let authToken: String?
    private let queue = DispatchQueue(label: "com.mysound.bridge")
    private let queueKey = DispatchSpecificKey<Void>()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let stateLock = NSLock()
    private let tabBroadcaster = StreamBroadcaster<[BrowserTab]>(initialValue: [])
    private let connectionStateBroadcaster = StreamBroadcaster<BridgeConnectionState>(initialValue: .stopped)

    private var isStarted = false
    private var listenerID: UUID?
    private var listener: NWListener?
    private var timerID: UUID?
    private var heartbeatTimer: DispatchSourceTimer?
    private var _actualPort: UInt16?
    private var sessions: [UUID: ClientSession] = [:]
    private var clientIndex: [String: UUID] = [:]
    private var pendingUpgrades: [String: PendingUpgrade] = [:]
    private var pinnedExtensionIDs: Set<String>

    /// Creates a bridge server configured to bind on `127.0.0.1` using `port` (or an ephemeral port when `0`).
    /// Only WebSocket upgrade requests whose `Origin` scheme matches `allowedOriginSchemes` (and, when enabled,
    /// pinned/allowed extension IDs and shared token) are accepted.
    public init(
        port: UInt16 = 48921,
        allowedOriginSchemes: Set<String> = ["chrome-extension"],
        allowedExtensionIDs: Set<String>? = nil,
        pinFirstExtensionOrigin: Bool = false,
        pinnedOriginsDefaultsKey: String? = "mysound.pinnedExtensionOrigins",
        authToken: String? = nil
    ) {
        self.requestedPort = port
        self.allowedOriginSchemes = Set(allowedOriginSchemes.map { $0.lowercased() })
        self.explicitAllowedExtensionIDs = allowedExtensionIDs.map { Set($0.map { $0.lowercased() }) }
        self.pinFirstExtensionOrigin = pinFirstExtensionOrigin
        self.pinnedOriginsDefaultsKey = pinFirstExtensionOrigin ? pinnedOriginsDefaultsKey : nil
        self.authToken = (authToken?.isEmpty == false) ? authToken : nil
        if pinFirstExtensionOrigin,
           let key = pinnedOriginsDefaultsKey,
           let saved = UserDefaults.standard.stringArray(forKey: key) {
            self.pinnedExtensionIDs = Set(saved.map { $0.lowercased() })
        } else {
            self.pinnedExtensionIDs = []
        }
        self.queue.setSpecific(key: self.queueKey, value: ())
    }

    deinit {
        stop()
        tabBroadcaster.finishAll()
        connectionStateBroadcaster.finishAll()
    }

    /// Returns the actual bound TCP port once the underlying `NWListener` enters `.ready`.
    public var actualPort: UInt16? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _actualPort
    }

    /// Starts listening for WebSocket connections on `127.0.0.1`. Idempotent if already started.
    public func start() throws {
        stateLock.lock()
        if isStarted {
            stateLock.unlock()
            return
        }

        let targetPort: NWEndpoint.Port
        if requestedPort == 0 {
            targetPort = .any
        } else if let explicitPort = NWEndpoint.Port(rawValue: requestedPort) {
            targetPort = explicitPort
        } else {
            let error = ListenerSetupError.invalidPort(requestedPort)
            connectionStateBroadcaster.send(.failed("Invalid port \(requestedPort)"))
            stateLock.unlock()
            throw error
        }

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = Self.maxWebSocketMessageSize
        wsOptions.setClientRequestHandler(queue) { [weak self] _, headers in
            guard let self else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            let origin = headers.first {
                $0.0.caseInsensitiveCompare("Origin") == .orderedSame
            }?.1
            let headerToken = headers.first {
                $0.0.caseInsensitiveCompare("X-MySound-Token") == .orderedSame
            }?.1
            let upgradeID = UUID().uuidString
            guard self.validateUpgradeRequest(origin: origin, headerToken: headerToken, upgradeID: upgradeID) else {
                return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
            }
            return NWProtocolWebSocket.Response(
                status: .accept,
                subprotocol: nil,
                additionalHeaders: [("X-MySound-Conn", upgradeID)]
            )
        }

        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: targetPort
        )

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            connectionStateBroadcaster.send(.failed(error.localizedDescription))
            stateLock.unlock()
            throw error
        }

        let newListenerID = UUID()
        let newTimerID = UUID()
        let newTimer = DispatchSource.makeTimerSource(queue: queue)
        newTimer.schedule(
            deadline: .now() + .seconds(Self.heartbeatSweepIntervalSeconds),
            repeating: .seconds(Self.heartbeatSweepIntervalSeconds),
            leeway: .seconds(1)
        )
        newTimer.setEventHandler { [weak self, newTimerID] in
            self?.handleHeartbeat(timerID: newTimerID)
        }

        newListener.stateUpdateHandler = { [weak self, newListenerID] state in
            self?.handleListenerState(listenerID: newListenerID, state: state)
        }
        newListener.newConnectionHandler = { [weak self, newListenerID] connection in
            self?.handleNewConnection(listenerID: newListenerID, connection: connection)
        }

        isStarted = true
        listenerID = newListenerID
        listener = newListener
        timerID = newTimerID
        heartbeatTimer = newTimer
        _actualPort = nil

        newListener.start(queue: queue)
        newTimer.resume()
        stateLock.unlock()
    }

    /// Stops listening, cancels active connections and heartbeats, clears cached tabs, and publishes `.stopped` and `[]`.
    public func stop() {
        stateLock.lock()
        let wasActive = isStarted || connectionStateBroadcaster.latestValue != .stopped || !sessions.isEmpty
        let activeListener = listener
        let activeTimer = heartbeatTimer
        let activeConnections = sessions.values.map(\.connection)

        isStarted = false
        listenerID = nil
        listener = nil
        timerID = nil
        heartbeatTimer = nil
        _actualPort = nil
        sessions.removeAll()
        clientIndex.removeAll()
        pendingUpgrades.removeAll()

        if wasActive {
            connectionStateBroadcaster.send(.stopped)
        }
        stateLock.unlock()

        if wasActive {
            tabBroadcaster.sendIfChanged([])
        }

        activeTimer?.cancel()
        for connection in activeConnections {
            connection.cancel()
        }
        activeListener?.cancel()
    }

    /// Sends a `setVolume` command to the matching connected client and optimistically updates the cached tab gain.
    public func setTabVolume(clientId: String, tabId: Int, gain: Float) {
        let clampedGain = GainLimits.clamp(gain)
        let target = updateSessionTab(clientId: clientId, tabId: tabId) { tab in
            tab.gain = clampedGain
        }
        guard let target else { return }
        send(.setVolume(tabId: tabId, gain: clampedGain), on: target.connection, sessionID: target.sessionID)
    }

    /// Sends a `setMute` command to the matching connected client and optimistically updates the cached tab mute state.
    public func setTabMuted(clientId: String, tabId: Int, muted: Bool) {
        let target = updateSessionTab(clientId: clientId, tabId: tabId) { tab in
            tab.isMuted = muted
        }
        guard let target else { return }
        send(.setMute(tabId: tabId, muted: muted), on: target.connection, sessionID: target.sessionID)
    }

    /// Sends a `resetTab` command to the matching connected client and optimistically resets the cached tab state.
    public func resetTab(clientId: String, tabId: Int) {
        let target = updateSessionTab(clientId: clientId, tabId: tabId) { tab in
            tab.gain = GainLimits.unity
            tab.isMuted = false
            tab.captureState = .idle
            tab.errorMessage = nil
        }
        guard let target else { return }
        send(.resetTab(tabId: tabId), on: target.connection, sessionID: target.sessionID)
    }

    /// Sends a `togglePlayPause` command to play or pause media inside the matching browser tab.
    public func toggleTabPlayPause(clientId: String, tabId: Int) {
        let target = updateSessionTab(clientId: clientId, tabId: tabId) { tab in
            if let isPlaying = tab.isPlaying {
                tab.isPlaying = !isPlaying
            }
        }
        guard let target else { return }
        send(.togglePlayPause(tabId: tabId), on: target.connection, sessionID: target.sessionID)
    }

    /// Sends a `seekBy` command to skip backward or forward inside the matching browser tab.
    public func seekTab(clientId: String, tabId: Int, deltaSeconds: Double) {
        let clamped = ServerMessage.clampedSeekDelta(deltaSeconds)
        guard let target = readyConnection(forClientId: clientId) else { return }
        send(.seekBy(tabId: tabId, deltaSeconds: clamped), on: target.connection, sessionID: target.sessionID)
    }

    /// Sends a `focusTab` command to activate and bring the matching browser tab/window to front.
    public func focusTab(clientId: String, tabId: Int) {
        guard let target = readyConnection(forClientId: clientId) else { return }
        send(.focusTab(tabId: tabId), on: target.connection, sessionID: target.sessionID)
    }

    /// Clears any Trust-On-First-Use (TOFU) pinned extension IDs so a reloaded/moved extension can pair.
    public func resetPinnedExtensions() {
        stateLock.lock()
        pinnedExtensionIDs.removeAll()
        if let key = pinnedOriginsDefaultsKey {
            UserDefaults.standard.removeObject(forKey: key)
        }
        stateLock.unlock()
    }

    /// Broadcasts `requestSync` to all ready client connections.
    public func requestSync() {
        let targets = activeReadyConnections()
        for (sessionID, connection) in targets {
            send(.requestSync, on: connection, sessionID: sessionID)
        }
    }

    /// Returns a multi-subscriber stream of merged browser tabs across all active clients.
    public func tabUpdates() -> AsyncStream<[BrowserTab]> {
        tabBroadcaster.stream()
    }

    /// Returns a multi-subscriber stream of bridge connection state updates.
    public func connectionStateUpdates() -> AsyncStream<BridgeConnectionState> {
        connectionStateBroadcaster.stream()
    }

    // MARK: - Listener & Connection Lifecycle

    private func handleListenerState(listenerID: UUID, state: NWListener.State) {
        var timerToCancel: DispatchSourceTimer?
        var listenerToCancel: NWListener?
        var connectionsToCancel: [NWConnection] = []

        stateLock.lock()
        guard isStarted, self.listenerID == listenerID, let currentListener = listener else {
            stateLock.unlock()
            return
        }

        switch state {
        case .ready:
            let boundPort = currentListener.port?.rawValue ?? requestedPort
            _actualPort = boundPort
            emitConnectionStateLocked()

        case let .failed(error):
            timerToCancel = heartbeatTimer
            listenerToCancel = listener
            connectionsToCancel = sessions.values.map(\.connection)

            isStarted = false
            self.listenerID = nil
            listener = nil
            timerID = nil
            heartbeatTimer = nil
            _actualPort = nil
            sessions.removeAll()
            clientIndex.removeAll()
            pendingUpgrades.removeAll()

            connectionStateBroadcaster.send(.failed(error.localizedDescription))
            stateLock.unlock()
            tabBroadcaster.sendIfChanged([])
            timerToCancel?.cancel()
            for connection in connectionsToCancel {
                connection.cancel()
            }
            listenerToCancel?.cancel()
            return

        case .cancelled:
            timerToCancel = heartbeatTimer
            connectionsToCancel = sessions.values.map(\.connection)

            isStarted = false
            self.listenerID = nil
            listener = nil
            timerID = nil
            heartbeatTimer = nil
            _actualPort = nil
            sessions.removeAll()
            clientIndex.removeAll()
            pendingUpgrades.removeAll()

            connectionStateBroadcaster.sendIfChanged(.stopped)
            stateLock.unlock()
            tabBroadcaster.sendIfChanged([])
            timerToCancel?.cancel()
            for connection in connectionsToCancel {
                connection.cancel()
            }
            return

        case .setup, .waiting:
            break

        @unknown default:
            break
        }
        stateLock.unlock()

        timerToCancel?.cancel()
        for connection in connectionsToCancel {
            connection.cancel()
        }
        listenerToCancel?.cancel()
    }

    private func handleNewConnection(listenerID: UUID, connection: NWConnection) {
        stateLock.lock()
        guard isStarted, self.listenerID == listenerID, sessions.count < Self.maxConnections else {
            stateLock.unlock()
            connection.cancel()
            return
        }

        let sessionID = UUID()
        sessions[sessionID] = ClientSession(id: sessionID, connection: connection)
        stateLock.unlock()

        connection.stateUpdateHandler = { [weak self, sessionID] state in
            self?.handleConnectionState(sessionID: sessionID, state: state)
        }
        connection.start(queue: queue)
    }

    private func handleConnectionState(sessionID: UUID, state: NWConnection.State) {
        switch state {
        case .ready:
            stateLock.lock()
            guard isStarted, var session = sessions[sessionID] else {
                stateLock.unlock()
                return
            }
            let wsMetadata = session.connection.metadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            let upgradeID = wsMetadata?.additionalServerHeaders?.first {
                $0.0.caseInsensitiveCompare("X-MySound-Conn") == .orderedSame
            }?.1
            guard let upgradeID, let pending = pendingUpgrades.removeValue(forKey: upgradeID) else {
                stateLock.unlock()
                cleanupSession(sessionID: sessionID, cancelConnection: true)
                return
            }
            session.originHost = pending.originHost
            session.isTransportReady = true
            session.lastSeen = Date()
            sessions[sessionID] = session
            let connection = session.connection
            stateLock.unlock()

            receiveNextMessage(on: connection, sessionID: sessionID)

        case .failed:
            cleanupSession(sessionID: sessionID, cancelConnection: true)

        case .cancelled:
            cleanupSession(sessionID: sessionID, cancelConnection: false)

        case .setup, .waiting, .preparing:
            break

        @unknown default:
            break
        }
    }

    private func receiveNextMessage(on connection: NWConnection, sessionID: UUID) {
        connection.receiveMessage { [weak self, sessionID] content, context, isComplete, error in
            self?.handleReceivedMessage(
                sessionID: sessionID,
                content: content,
                context: context,
                isComplete: isComplete,
                error: error
            )
        }
    }

    private func handleReceivedMessage(
        sessionID: UUID,
        content: Data?,
        context: NWConnection.ContentContext?,
        isComplete: Bool,
        error: NWError?
    ) {
        if error != nil {
            cleanupSession(sessionID: sessionID, cancelConnection: true)
            return
        }

        let wsMetadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            as? NWProtocolWebSocket.Metadata

        if wsMetadata?.opcode == .close || (content == nil && isComplete && wsMetadata == nil) {
            cleanupSession(sessionID: sessionID, cancelConnection: true)
            return
        }

        if wsMetadata?.opcode == .text, let data = content {
            if let message = try? decoder.decode(ClientMessage.self, from: data) {
                processClientMessage(message, from: sessionID)
            }
        }

        if let connection = activeConnection(for: sessionID) {
            receiveNextMessage(on: connection, sessionID: sessionID)
        }
    }

    private func processClientMessage(_ message: ClientMessage, from sessionID: UUID) {
        switch message {
        case let .hello(version, rawClientId, browserName, token):
            let clientId = rawClientId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard version == Self.supportedProtocolVersion,
                  !clientId.isEmpty,
                  clientId.count <= 128 else {
                cleanupSession(sessionID: sessionID, cancelConnection: true)
                return
            }
            if let expectedToken = authToken {
                guard let token, Self.constantTimeEqual(token, expectedToken) else {
                    cleanupSession(sessionID: sessionID, cancelConnection: true)
                    return
                }
            }

            var replacedConnection: NWConnection?

            stateLock.lock()
            guard isStarted, var session = sessions[sessionID], session.isTransportReady else {
                stateLock.unlock()
                return
            }

            if pinFirstExtensionOrigin {
                guard let host = session.originHost else {
                    stateLock.unlock()
                    cleanupSession(sessionID: sessionID, cancelConnection: true)
                    return
                }
                if pinnedExtensionIDs.isEmpty {
                    pinnedExtensionIDs.insert(host)
                    if let key = pinnedOriginsDefaultsKey {
                        UserDefaults.standard.set(Array(pinnedExtensionIDs), forKey: key)
                    }
                } else if !pinnedExtensionIDs.contains(host) {
                    stateLock.unlock()
                    cleanupSession(sessionID: sessionID, cancelConnection: true)
                    return
                }
            }

            if let previousClientId = session.clientId,
               previousClientId != clientId,
               clientIndex[previousClientId] == sessionID {
                clientIndex.removeValue(forKey: previousClientId)
            }

            var removedTabs = false
            if let oldSessionID = clientIndex[clientId],
               oldSessionID != sessionID,
               let oldSession = sessions.removeValue(forKey: oldSessionID) {
                replacedConnection = oldSession.connection
                removedTabs = !oldSession.tabs.isEmpty
            }

            session.isHandshakeComplete = true
            session.clientId = clientId
            session.browserName = browserName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Browser"
                : browserName
            session.lastSeen = Date()
            sessions[sessionID] = session
            clientIndex[clientId] = sessionID

            var tabsSnapshotToEmit: [BrowserTab]?
            if removedTabs {
                tabsSnapshotToEmit = Self.mergedSortedTabs(from: sessions)
            }
            emitConnectionStateLocked()
            let connection = session.connection
            stateLock.unlock()

            if let tabsSnapshotToEmit {
                tabBroadcaster.sendIfChanged(tabsSnapshotToEmit)
            }
            replacedConnection?.cancel()
            send(.welcome(version: Self.supportedProtocolVersion, serverName: "My-Sound"), on: connection, sessionID: sessionID)
            send(.requestSync, on: connection, sessionID: sessionID)

        case let .tabsUpdate(clientId, wireTabs):
            stateLock.lock()
            guard isStarted,
                  var session = sessions[sessionID],
                  session.isHandshakeComplete,
                  let effectiveClientId = session.clientId,
                  effectiveClientId == clientId else {
                stateLock.unlock()
                return
            }

            let browserName = session.browserName ?? "Browser"
            let boundedTabs = wireTabs.prefix(Self.maxTabsPerClient)
            var updatedTabs: [Int: BrowserTab] = [:]
            updatedTabs.reserveCapacity(boundedTabs.count)
            for wireTab in boundedTabs {
                let tab = wireTab.toBrowserTab(clientId: effectiveClientId, browserName: browserName)
                updatedTabs[tab.tabId] = tab
            }

            session.tabs = updatedTabs
            session.lastSeen = Date()
            sessions[sessionID] = session
            let tabsSnapshot = Self.mergedSortedTabs(from: sessions)
            stateLock.unlock()

            tabBroadcaster.sendIfChanged(tabsSnapshot)

        case let .tabState(clientId, tabId, gain, muted, captureState, errorMessage):
            stateLock.lock()
            guard isStarted,
                  var session = sessions[sessionID],
                  session.isHandshakeComplete,
                  let effectiveClientId = session.clientId,
                  effectiveClientId == clientId else {
                stateLock.unlock()
                return
            }

            session.lastSeen = Date()
            var tabsSnapshot: [BrowserTab]?
            if var tab = session.tabs[tabId] {
                tab.gain = GainLimits.clamp(gain)
                tab.isMuted = muted
                tab.captureState = captureState
                tab.errorMessage = errorMessage
                session.tabs[tabId] = tab
                sessions[sessionID] = session
                tabsSnapshot = Self.mergedSortedTabs(from: sessions)
            } else {
                sessions[sessionID] = session
            }
            stateLock.unlock()

            if let tabsSnapshot {
                tabBroadcaster.sendIfChanged(tabsSnapshot)
            }

        case .pong:
            stateLock.lock()
            if isStarted, var session = sessions[sessionID], session.isHandshakeComplete {
                session.lastSeen = Date()
                sessions[sessionID] = session
            }
            stateLock.unlock()
        }
    }

    private func handleHeartbeat(timerID: UUID) {
        let now = Date()
        stateLock.lock()
        guard isStarted, self.timerID == timerID else {
            stateLock.unlock()
            return
        }

        pendingUpgrades = pendingUpgrades.filter {
            now.timeIntervalSince($0.value.createdAt) <= Self.handshakeTimeoutSeconds
        }

        var expiredSessionIDs: [UUID] = []
        var pingTargets: [(UUID, NWConnection)] = []

        for (sessionID, var session) in sessions {
            if !session.isTransportReady || !session.isHandshakeComplete {
                if now.timeIntervalSince(session.connectedAt) > Self.handshakeTimeoutSeconds {
                    expiredSessionIDs.append(sessionID)
                }
                continue
            }

            if now.timeIntervalSince(session.lastSeen) > Self.heartbeatTimeoutSeconds {
                expiredSessionIDs.append(sessionID)
                continue
            }

            if now.timeIntervalSince(session.lastPingSent ?? .distantPast) >= Self.pingIntervalSeconds {
                session.lastPingSent = now
                sessions[sessionID] = session
                pingTargets.append((sessionID, session.connection))
            }
        }
        stateLock.unlock()

        for expiredID in expiredSessionIDs {
            cleanupSession(sessionID: expiredID, cancelConnection: true)
        }

        guard !pingTargets.isEmpty else { return }
        let pingMessage = ServerMessage.ping(timestamp: Int64(now.timeIntervalSince1970))
        for (sessionID, connection) in pingTargets {
            send(pingMessage, on: connection, sessionID: sessionID)
        }
    }

    private func validateUpgradeRequest(origin: String?, headerToken: String?, upgradeID: String) -> Bool {
        guard Self.isAllowedOrigin(origin, allowedSchemes: allowedOriginSchemes),
              let originHost = Self.extractOriginHost(from: origin) else {
            return false
        }

        if let explicitAllowedExtensionIDs, !explicitAllowedExtensionIDs.contains(originHost) {
            return false
        }

        if let expectedToken = authToken, let headerToken, !Self.constantTimeEqual(headerToken, expectedToken) {
            return false
        }

        let now = Date()
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted else { return false }

        pendingUpgrades = pendingUpgrades.filter {
            now.timeIntervalSince($0.value.createdAt) <= Self.handshakeTimeoutSeconds
        }
        guard pendingUpgrades.count < Self.maxConnections * 4 else {
            return false
        }

        if pinFirstExtensionOrigin, !pinnedExtensionIDs.isEmpty, !pinnedExtensionIDs.contains(originHost) {
            return false
        }

        pendingUpgrades[upgradeID] = PendingUpgrade(originHost: originHost, createdAt: now)
        return true
    }

    internal static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let lhsByte: UInt8 = i < a.count ? a[i] : 0
            let rhsByte: UInt8 = i < b.count ? b[i] : 0
            diff |= (lhsByte ^ rhsByte)
        }
        return diff == 0
    }

    internal static func extractOriginHost(from rawOrigin: String?) -> String? {
        guard let trimmed = rawOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              let components = URLComponents(string: trimmed),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host
    }

    internal static func isAllowedOrigin(
        _ rawOrigin: String?,
        allowedSchemes: Set<String> = ["chrome-extension"]
    ) -> Bool {
        guard let trimmed = rawOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        return host.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 97 && v <= 122) || (v >= 65 && v <= 90) || (v >= 48 && v <= 57) || v == 45 || v == 95
        }
    }

    // MARK: - Helpers

    private func send(_ message: ServerMessage, on connection: NWConnection, sessionID: UUID) {
        let encodedData: Data?
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            encodedData = try? encoder.encode(message)
        } else {
            encodedData = try? JSONEncoder().encode(message)
        }
        guard let data = encodedData else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(
            content: data,
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed { [weak self, sessionID] error in
                if error != nil {
                    self?.cleanupSession(sessionID: sessionID, cancelConnection: true)
                }
            }
        )
    }

    private func updateSessionTab(
        clientId: String,
        tabId: Int,
        mutate: (inout BrowserTab) -> Void
    ) -> (sessionID: UUID, connection: NWConnection)? {
        stateLock.lock()
        guard isStarted,
              let sessionID = clientIndex[clientId],
              var session = sessions[sessionID],
              session.isTransportReady,
              session.isHandshakeComplete else {
            stateLock.unlock()
            return nil
        }

        var tabsSnapshot: [BrowserTab]?
        if var tab = session.tabs[tabId] {
            mutate(&tab)
            session.tabs[tabId] = tab
            sessions[sessionID] = session
            tabsSnapshot = Self.mergedSortedTabs(from: sessions)
        }
        let target = (sessionID, session.connection)
        stateLock.unlock()

        if let tabsSnapshot {
            tabBroadcaster.sendIfChanged(tabsSnapshot)
        }
        return target
    }

    private func activeReadyConnections() -> [(UUID, NWConnection)] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted else { return [] }
        return sessions.values
            .filter { $0.isTransportReady && $0.isHandshakeComplete }
            .map { ($0.id, $0.connection) }
    }

    private func readyConnection(forClientId clientId: String) -> (sessionID: UUID, connection: NWConnection)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted,
              let sessionID = clientIndex[clientId],
              let session = sessions[sessionID],
              session.isTransportReady,
              session.isHandshakeComplete else {
            return nil
        }
        return (sessionID, session.connection)
    }

    private func activeConnection(for sessionID: UUID) -> NWConnection? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard isStarted else { return nil }
        return sessions[sessionID]?.connection
    }

    private func cleanupSession(sessionID: UUID, cancelConnection: Bool) {
        stateLock.lock()
        guard let removedSession = sessions.removeValue(forKey: sessionID) else {
            stateLock.unlock()
            return
        }

        if let clientId = removedSession.clientId, clientIndex[clientId] == sessionID {
            clientIndex.removeValue(forKey: clientId)
        }

        var tabsSnapshot: [BrowserTab]?
        if !removedSession.tabs.isEmpty {
            tabsSnapshot = Self.mergedSortedTabs(from: sessions)
        }
        emitConnectionStateLocked()
        stateLock.unlock()

        if let tabsSnapshot {
            tabBroadcaster.sendIfChanged(tabsSnapshot)
        }
        if cancelConnection {
            removedSession.connection.cancel()
        }
    }

    private func emitConnectionStateLocked() {
        guard isStarted, let port = _actualPort else { return }
        let connectedCount = sessions.values.filter { $0.isTransportReady && $0.isHandshakeComplete }.count
        connectionStateBroadcaster.sendIfChanged(.listening(port: port, connectedClients: connectedCount))
    }

    private static func mergedSortedTabs(from sessions: [UUID: ClientSession]) -> [BrowserTab] {
        sessions.values
            .flatMap { $0.tabs.values }
            .sorted { lhs, rhs in
                if lhs.browserName != rhs.browserName {
                    return lhs.browserName < rhs.browserName
                }
                let lhsWindow = lhs.windowId ?? 0
                let rhsWindow = rhs.windowId ?? 0
                if lhsWindow != rhsWindow {
                    return lhsWindow < rhsWindow
                }
                if lhs.tabId != rhs.tabId {
                    return lhs.tabId < rhs.tabId
                }
                return lhs.clientId < rhs.clientId
            }
    }
}
