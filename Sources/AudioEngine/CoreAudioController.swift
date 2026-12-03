import CoreAudio
import Foundation
import MySoundCore

/// Production macOS CoreAudio process-tap mixer implementing `AudioControllerProtocol`.
///
/// Lazily spins up per-app `AppTapSession`s only when an app's gain differs from unity (`1.0`)
/// or when muted, ensuring zero audio overhead for untouched apps.
public final class CoreAudioController: AudioControllerProtocol, @unchecked Sendable {
    private struct DesiredState: Equatable {
        var gain: Float = GainLimits.unity
        var isMuted: Bool = false

        var requiresTap: Bool {
            isMuted || abs(gain - GainLimits.unity) > 0.001
        }
    }

    private let stateQueue = DispatchQueue(label: "com.mysound.audio.controller", qos: .userInitiated)
    private let stateQueueKey = DispatchSpecificKey<UInt8>()

    private let appBroadcaster = StateBroadcaster<[AudioApp]>(initialValue: [])
    private let permissionBroadcaster = StateBroadcaster<AudioPermissionStatus>(initialValue: .unknown)

    // Strictly confined to `stateQueue`.
    private var isStarted = false
    private var processMonitor: ProcessMonitor?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var currentOutputDeviceID: AudioDeviceID?
    private var currentOutputDeviceUID: String?
    private var discoveredProcesses: [DiscoveredAudioProcess] = []
    private var desiredStates: [String: DesiredState] = [:]
    private var activeSessions: [String: any TapSessionManaging] = [:]
    private var permissionWarningApps: Set<String> = []
    private var lastPermissionStatus: AudioPermissionStatus = .unknown

    public init() {
        stateQueue.setSpecific(key: stateQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func start() throws {
        try CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            guard !isStarted else { return }

            if let output = try? CoreAudioHelpers.defaultOutputDeviceUID() {
                currentOutputDeviceID = output.deviceID
                currentOutputDeviceUID = output.uid
            }

            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleDefaultOutputDeviceChangedLocked()
            }
            var address = CoreAudioHelpers.propertyAddress(
                selector: kAudioHardwarePropertyDefaultOutputDevice
            )
            let status = AudioObjectAddPropertyListenerBlock(
                CoreAudioHelpers.systemObjectID,
                &address,
                stateQueue,
                listener
            )
            guard status == noErr else {
                throw CoreAudioError.osStatus(
                    status,
                    operation: "AudioObjectAddPropertyListenerBlock(kAudioHardwarePropertyDefaultOutputDevice)"
                )
            }
            defaultOutputListener = listener

            let monitor = ProcessMonitor { [weak self] processes in
                self?.enqueueProcessUpdate(processes)
            }
            do {
                try monitor.start()
            } catch {
                removeDefaultOutputListenerLocked()
                throw error
            }

            processMonitor = monitor
            isStarted = true
        }
    }

    public func stop() {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            processMonitor?.stop()
            processMonitor = nil

            removeDefaultOutputListenerLocked()

            for session in activeSessions.values {
                session.teardownSync()
            }
            activeSessions.removeAll()
            permissionWarningApps.removeAll()
            currentOutputDeviceID = nil
            currentOutputDeviceUID = nil
            isStarted = false

            emitAppsLocked(force: true)
        }
    }

    public func refreshApps() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            if let monitor = self.processMonitor {
                monitor.refreshNow()
            } else {
                self.emitAppsLocked(force: true)
            }
        }
    }

    public func setVolume(forAppID appID: String, gain: Float) {
        let clamped = GainLimits.clamp(gain)
        stateQueue.async { [weak self] in
            guard let self else { return }
            var desired = self.desiredStates[appID] ?? DesiredState()
            desired.gain = clamped
            self.desiredStates[appID] = desired

            if let process = self.discoveredProcesses.first(where: { $0.id == appID }) {
                self.reconcileSessionLocked(for: process)
            }
            self.emitAppsLocked(force: false)
        }
    }

    public func setMuted(forAppID appID: String, muted: Bool) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            var desired = self.desiredStates[appID] ?? DesiredState()
            desired.isMuted = muted
            self.desiredStates[appID] = desired

            if let process = self.discoveredProcesses.first(where: { $0.id == appID }) {
                self.reconcileSessionLocked(for: process)
            }
            self.emitAppsLocked(force: false)
        }
    }

    public func resetAll() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.desiredStates.removeAll()

            for session in self.activeSessions.values {
                session.teardownSync()
            }
            self.activeSessions.removeAll()
            self.permissionWarningApps.removeAll()

            if case .possiblyDenied = self.lastPermissionStatus {
                self.updatePermissionStatusLocked(.unknown)
            }

            self.emitAppsLocked(force: true)
        }
    }

    public func appUpdates() -> AsyncStream<[AudioApp]> {
        appBroadcaster.stream()
    }

    public func permissionStatusUpdates() -> AsyncStream<AudioPermissionStatus> {
        permissionBroadcaster.stream()
    }

    // MARK: - Queue-Confined Reconciliation

    private func enqueueProcessUpdate(_ processes: [DiscoveredAudioProcess]) {
        stateQueue.async { [weak self] in
            self?.handleProcessUpdateLocked(processes)
        }
    }

    private func handleProcessUpdateLocked(_ processes: [DiscoveredAudioProcess]) {
        guard isStarted else { return }
        discoveredProcesses = processes

        let activeIDs = Set(processes.map(\.id))
        let terminatedIDs = activeSessions.keys.filter { !activeIDs.contains($0) }
        for terminatedID in terminatedIDs {
            if let session = activeSessions.removeValue(forKey: terminatedID) {
                session.teardownSync()
            }
            permissionWarningApps.remove(terminatedID)
        }

        reconcileAllSessionsLocked()
        emitAppsLocked(force: false)
    }

    private func handleDefaultOutputDeviceChangedLocked() {
        guard isStarted else { return }

        let latestOutput = try? CoreAudioHelpers.defaultOutputDeviceUID()
        if latestOutput?.deviceID == currentOutputDeviceID,
           latestOutput?.uid == currentOutputDeviceUID {
            return
        }

        currentOutputDeviceID = latestOutput?.deviceID
        currentOutputDeviceUID = latestOutput?.uid

        for session in activeSessions.values {
            session.teardownSync()
        }
        activeSessions.removeAll()

        reconcileAllSessionsLocked()
        emitAppsLocked(force: true)
    }

    private func reconcileAllSessionsLocked() {
        for process in discoveredProcesses {
            reconcileSessionLocked(for: process)
        }
    }

    private func reconcileSessionLocked(for process: DiscoveredAudioProcess) {
        let desired = desiredStates[process.id] ?? DesiredState()

        guard isStarted, desired.requiresTap else {
            if let existing = activeSessions.removeValue(forKey: process.id) {
                existing.teardownSync()
            }
            permissionWarningApps.remove(process.id)
            return
        }

        if let existing = activeSessions[process.id] {
            if existing.processObjectIDs == process.processObjectIDs {
                existing.setGain(desired.gain)
                existing.setMuted(desired.isMuted)
                existing.updateRunningOutput(process.isRunningOutput)
                return
            }
            // Process object list changed (e.g. browser helper spawned); rebuild tap cleanly.
            activeSessions.removeValue(forKey: process.id)
            existing.teardownSync()
        }

        if currentOutputDeviceUID == nil,
           let output = try? CoreAudioHelpers.defaultOutputDeviceUID() {
            currentOutputDeviceID = output.deviceID
            currentOutputDeviceUID = output.uid
        }

        guard let outputUID = currentOutputDeviceUID else {
            return
        }

        if #available(macOS 14.2, *) {
            do {
                let session = try AppTapSession(
                    appID: process.id,
                    appName: process.name,
                    processObjectIDs: process.processObjectIDs,
                    outputDeviceUID: outputUID,
                    initialGain: desired.gain,
                    initialMuted: desired.isMuted,
                    isRunningOutput: process.isRunningOutput,
                    onPermissionStateChange: { [weak self] status in
                        self?.enqueuePermissionUpdate(forAppID: process.id, status: status)
                    }
                )
                activeSessions[process.id] = session
            } catch {
                // Keep controller resilient if HAL refuses a tap (e.g. transient exit or denied TCC).
            }
        }
    }

    private func enqueuePermissionUpdate(
        forAppID appID: String,
        status: AudioPermissionStatus
    ) {
        stateQueue.async { [weak self] in
            guard let self, self.isStarted, self.activeSessions[appID] != nil else { return }

            switch status {
            case .granted:
                self.permissionWarningApps.remove(appID)
                if self.permissionWarningApps.isEmpty {
                    self.updatePermissionStatusLocked(.granted)
                }
            case .possiblyDenied(let appName):
                self.permissionWarningApps.insert(appID)
                self.updatePermissionStatusLocked(.possiblyDenied(appName: appName))
            case .unknown:
                break
            }

            self.emitAppsLocked(force: false)
        }
    }

    private func updatePermissionStatusLocked(_ status: AudioPermissionStatus) {
        guard status != lastPermissionStatus else { return }
        lastPermissionStatus = status
        permissionBroadcaster.send(status)
    }

    private func emitAppsLocked(force: Bool) {
        let apps = discoveredProcesses.map { process in
            let desired = desiredStates[process.id] ?? DesiredState()
            return AudioApp(
                id: process.id,
                pid: process.pid,
                processObjectIDs: process.processObjectIDs,
                name: process.name,
                bundleIdentifier: process.bundleIdentifier,
                isRunningOutput: process.isRunningOutput,
                gain: desired.gain,
                isMuted: desired.isMuted,
                isTapActive: activeSessions[process.id] != nil,
                permissionWarning: permissionWarningApps.contains(process.id)
            )
        }

        if force || apps != appBroadcaster.currentValue {
            appBroadcaster.send(apps)
        }
    }

    private func removeDefaultOutputListenerLocked() {
        guard let listener = defaultOutputListener else { return }
        var address = CoreAudioHelpers.propertyAddress(
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            CoreAudioHelpers.systemObjectID,
            &address,
            stateQueue,
            listener
        )
        defaultOutputListener = nil
    }
}
