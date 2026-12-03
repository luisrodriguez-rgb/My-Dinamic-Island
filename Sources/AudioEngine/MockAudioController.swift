import Foundation
import MySoundCore
import os

/// In-memory `AudioControllerProtocol` implementation for SwiftUI previews, UI development, and unit tests.
public final class MockAudioController: AudioControllerProtocol, @unchecked Sendable {
    public static let sampleApps: [AudioApp] = [
        AudioApp(
            id: "com.spotify.client",
            pid: 4102,
            processObjectIDs: [101],
            name: "Spotify",
            bundleIdentifier: "com.spotify.client",
            isRunningOutput: true,
            gain: 0.75,
            isMuted: false,
            isTapActive: true,
            permissionWarning: false
        ),
        AudioApp(
            id: "com.apple.Music",
            pid: 4210,
            processObjectIDs: [102],
            name: "Music",
            bundleIdentifier: "com.apple.Music",
            isRunningOutput: true,
            gain: 1.0,
            isMuted: false,
            isTapActive: false,
            permissionWarning: false
        ),
        AudioApp(
            id: "com.hnc.Discord",
            pid: 4388,
            processObjectIDs: [103, 104],
            name: "Discord",
            bundleIdentifier: "com.hnc.Discord",
            isRunningOutput: true,
            gain: 1.35,
            isMuted: false,
            isTapActive: true,
            permissionWarning: false
        ),
        AudioApp(
            id: "us.zoom.xos",
            pid: 4512,
            processObjectIDs: [105],
            name: "zoom.us",
            bundleIdentifier: "us.zoom.xos",
            isRunningOutput: false,
            gain: 1.0,
            isMuted: false,
            isTapActive: false,
            permissionWarning: false
        )
    ]

    private struct State {
        var apps: [AudioApp]
        var permissionStatus: AudioPermissionStatus = .unknown
        var isStarted: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private let appBroadcaster: StateBroadcaster<[AudioApp]>
    private let permissionBroadcaster: StateBroadcaster<AudioPermissionStatus>

    public init(initialApps: [AudioApp] = MockAudioController.sampleApps) {
        self.stateLock = OSAllocatedUnfairLock(initialState: State(apps: initialApps))
        self.appBroadcaster = StateBroadcaster(initialValue: initialApps)
        self.permissionBroadcaster = StateBroadcaster(initialValue: .unknown)
    }

    public func start() throws {
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            state.isStarted = true
            for index in state.apps.indices {
                state.apps[index].isTapActive = Self.shouldTapBeActive(state.apps[index])
            }
            return state.apps
        }
        appBroadcaster.send(snapshot)
    }

    public func stop() {
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            state.isStarted = false
            for index in state.apps.indices {
                state.apps[index].isTapActive = false
            }
            return state.apps
        }
        appBroadcaster.send(snapshot)
    }

    public func refreshApps() {
        let snapshot = stateLock.withLock { $0.apps }
        appBroadcaster.send(snapshot)
    }

    public func setVolume(forAppID appID: String, gain: Float) {
        let clamped = GainLimits.clamp(gain)
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            guard let index = state.apps.firstIndex(where: { $0.id == appID }) else {
                return state.apps
            }
            state.apps[index].gain = clamped
            state.apps[index].isTapActive = Self.shouldTapBeActive(state.apps[index])
            return state.apps
        }
        appBroadcaster.send(snapshot)
    }

    public func setMuted(forAppID appID: String, muted: Bool) {
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            guard let index = state.apps.firstIndex(where: { $0.id == appID }) else {
                return state.apps
            }
            state.apps[index].isMuted = muted
            state.apps[index].isTapActive = Self.shouldTapBeActive(state.apps[index])
            return state.apps
        }
        appBroadcaster.send(snapshot)
    }

    public func resetAll() {
        let (appsSnapshot, permissionReset) = stateLock.withLock { state -> ([AudioApp], AudioPermissionStatus?) in
            for index in state.apps.indices {
                state.apps[index].gain = GainLimits.unity
                state.apps[index].isMuted = false
                state.apps[index].isTapActive = false
                state.apps[index].permissionWarning = false
            }
            var newPermission: AudioPermissionStatus?
            if case .possiblyDenied = state.permissionStatus {
                state.permissionStatus = .unknown
                newPermission = .unknown
            }
            return (state.apps, newPermission)
        }
        if let permissionReset {
            permissionBroadcaster.send(permissionReset)
        }
        appBroadcaster.send(appsSnapshot)
    }

    public func setSimulatedApps(_ apps: [AudioApp]) {
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            state.apps = apps
            return state.apps
        }
        appBroadcaster.send(snapshot)
    }

    public func setSimulatedPermissionStatus(_ status: AudioPermissionStatus) {
        let snapshot = stateLock.withLock { state -> [AudioApp] in
            state.permissionStatus = status
            for index in state.apps.indices {
                switch status {
                case .possiblyDenied(let appName):
                    state.apps[index].permissionWarning = (state.apps[index].name == appName)
                case .granted, .unknown:
                    state.apps[index].permissionWarning = false
                }
            }
            return state.apps
        }
        permissionBroadcaster.send(status)
        appBroadcaster.send(snapshot)
    }

    public func appUpdates() -> AsyncStream<[AudioApp]> {
        appBroadcaster.stream()
    }

    public func permissionStatusUpdates() -> AsyncStream<AudioPermissionStatus> {
        permissionBroadcaster.stream()
    }

    private static func shouldTapBeActive(_ app: AudioApp) -> Bool {
        app.isMuted || abs(app.gain - GainLimits.unity) > 0.001
    }
}
