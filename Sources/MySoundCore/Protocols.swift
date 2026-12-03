import Foundation

public protocol AudioControllerProtocol: AnyObject, Sendable {
    func start() throws
    func stop()
    func refreshApps()
    func setVolume(forAppID appID: String, gain: Float)
    func setMuted(forAppID appID: String, muted: Bool)
    func resetAll()
    func appUpdates() -> AsyncStream<[AudioApp]>
    func permissionStatusUpdates() -> AsyncStream<AudioPermissionStatus>
}

public protocol BridgeServiceProtocol: AnyObject, Sendable {
    func start() throws
    func stop()
    func setTabVolume(clientId: String, tabId: Int, gain: Float)
    func setTabMuted(clientId: String, tabId: Int, muted: Bool)
    func resetTab(clientId: String, tabId: Int)
    func toggleTabPlayPause(clientId: String, tabId: Int)
    func seekTab(clientId: String, tabId: Int, deltaSeconds: Double)
    func focusTab(clientId: String, tabId: Int)
    func requestSync()
    func resetPinnedExtensions()
    func tabUpdates() -> AsyncStream<[BrowserTab]>
    func connectionStateUpdates() -> AsyncStream<BridgeConnectionState>
    func safariStatusUpdates() -> AsyncStream<SafariBridgeStatus>
}

public extension BridgeServiceProtocol {
    func resetPinnedExtensions() {}

    func safariStatusUpdates() -> AsyncStream<SafariBridgeStatus> {
        AsyncStream { continuation in
            continuation.yield(.inactive)
        }
    }
}
