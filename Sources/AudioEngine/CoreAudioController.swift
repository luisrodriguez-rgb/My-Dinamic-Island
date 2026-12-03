import AppKit
import CoreAudio
import Foundation
import MySoundCore
import os

/// Production macOS CoreAudio process-tap mixer implementing `AudioControllerProtocol`.
///
/// Lazily spins up per-app `AppTapSession`s only when an app's gain differs from unity (`1.0`)
/// or when muted, and debounces teardown when returning to unity to avoid audible glitches
/// while scrubbing across 100%.
public final class CoreAudioController: AudioControllerProtocol, @unchecked Sendable {
    internal typealias DefaultOutputProvider = @Sendable () -> (deviceID: AudioDeviceID, uid: String)?
    internal typealias SessionFactory = @Sendable (
        _ process: DiscoveredAudioProcess,
        _ outputDeviceID: AudioDeviceID?,
        _ outputUID: String,
        _ gain: Float,
        _ muted: Bool,
        _ onPermissionStateChange: @escaping @Sendable (AudioPermissionStatus) -> Void
    ) throws -> any TapSessionManaging

    private struct DesiredState: Equatable {
        var gain: Float = GainLimits.unity
        var isMuted: Bool = false

        var requiresTap: Bool {
            isMuted || abs(gain - GainLimits.unity) > 0.001
        }
    }

    private static let logger = Logger(subsystem: "com.mysound.app", category: "AudioEngine")
    private static let teardownDebounceSeconds: TimeInterval = 1.5
    private static let emitDebounceDelay: DispatchTimeInterval = .milliseconds(50)
    private static let sampleRateRebuildDelay: DispatchTimeInterval = .milliseconds(100)
    private static let wakeRebuildDelay: DispatchTimeInterval = .milliseconds(350)

    private let stateQueue = DispatchQueue(label: "com.mysound.audio.controller", qos: .userInitiated)
    private let stateQueueKey = DispatchSpecificKey<UInt8>()
    private let onSafariAudioRunningChanged: (@Sendable (Bool) -> Void)?
    private let defaultOutputProvider: DefaultOutputProvider
    private let sessionFactory: SessionFactory
    private let skipSystemMonitorForTesting: Bool

    private let appBroadcaster = StateBroadcaster<[AudioApp]>(initialValue: [])
    private let permissionBroadcaster = StateBroadcaster<AudioPermissionStatus>(initialValue: .unknown)

    // Strictly confined to `stateQueue`.
    private var isStarted = false
    private var processMonitor: ProcessMonitor?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var serviceRestartedListener: AudioObjectPropertyListenerBlock?
    private var observedOutputDeviceID: AudioDeviceID?
    private var sampleRateListener: AudioObjectPropertyListenerBlock?
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private var pendingWakeRebuildWorkItem: DispatchWorkItem?
    private var pendingSampleRateRebuildWorkItem: DispatchWorkItem?
    private var currentOutputDeviceID: AudioDeviceID?
    private var currentOutputDeviceUID: String?
    private var discoveredProcesses: [DiscoveredAudioProcess] = []
    private var desiredStates: [String: DesiredState] = [:]
    private var activeSessions: [String: any TapSessionManaging] = [:]
    private var pendingTeardowns: [String: DispatchWorkItem] = [:]
    private var pendingEmitWorkItem: DispatchWorkItem?
    private var tapErrors: [String: String] = [:]
    private var permissionWarningApps: [String: String] = [:]
    private var lastPermissionStatus: AudioPermissionStatus = .unknown
    private var lastSafariRunningOutput = false

    public init(onSafariAudioRunningChanged: (@Sendable (Bool) -> Void)? = nil) {
        self.onSafariAudioRunningChanged = onSafariAudioRunningChanged
        self.defaultOutputProvider = { try? CoreAudioHelpers.defaultOutputDeviceUID() }
        self.sessionFactory = { process, outputDeviceID, outputUID, initialGain, initialMuted, onPermissionStateChange in
            guard #available(macOS 14.2, *) else {
                throw CoreAudioError.unsupportedOSVersion
            }
            return try AppTapSession(
                appID: process.id,
                appName: process.name,
                processObjectIDs: process.processObjectIDs,
                outputDeviceID: outputDeviceID,
                outputDeviceUID: outputUID,
                initialGain: initialGain,
                initialMuted: initialMuted,
                isRunningOutput: process.isRunningOutput,
                onPermissionStateChange: onPermissionStateChange
            )
        }
        self.skipSystemMonitorForTesting = false
        stateQueue.setSpecific(key: stateQueueKey, value: 1)
    }

    internal init(
        onSafariAudioRunningChanged: (@Sendable (Bool) -> Void)? = nil,
        defaultOutputProvider: @escaping DefaultOutputProvider,
        sessionFactory: @escaping SessionFactory,
        skipSystemMonitorForTesting: Bool = true
    ) {
        self.onSafariAudioRunningChanged = onSafariAudioRunningChanged
        self.defaultOutputProvider = defaultOutputProvider
        self.sessionFactory = sessionFactory
        self.skipSystemMonitorForTesting = skipSystemMonitorForTesting
        stateQueue.setSpecific(key: stateQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func start() throws {
        try CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            guard !isStarted else { return }

            if let output = defaultOutputProvider() {
                currentOutputDeviceID = output.deviceID
                currentOutputDeviceUID = output.uid
            }

            installWorkspaceObserversLocked()

            if !skipSystemMonitorForTesting {
                do {
                    try installSystemListenersLocked()
                } catch {
                    removeWorkspaceObserversLocked()
                    throw error
                }
                installOutputDeviceListenerLocked()

                let monitor = ProcessMonitor { [weak self] processes in
                    self?.enqueueProcessUpdate(processes)
                }
                do {
                    try monitor.start()
                } catch {
                    removeSystemListenersLocked()
                    removeWorkspaceObserversLocked()
                    throw error
                }
                processMonitor = monitor
            }

            isStarted = true
        }
    }

    public func stop() {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            processMonitor?.stop()
            processMonitor = nil

            removeWorkspaceObserversLocked()
            removeSystemListenersLocked()
            cancelWakeAndSampleRateWorkLocked()
            cancelAllPendingTeardownsLocked()

            for session in activeSessions.values {
                session.teardownSync()
            }
            pendingEmitWorkItem?.cancel()
            pendingEmitWorkItem = nil
            activeSessions.removeAll()
            tapErrors.removeAll()
            permissionWarningApps.removeAll()
            reconcilePermissionStatusLocked(grantedFallback: false)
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

            if desired.requiresTap,
               let existing = self.activeSessions[appID],
               self.pendingTeardowns[appID] == nil {
                // Fast path during slider drag: update atomic float directly without rescanning processes.
                existing.setGain(clamped)
                self.scheduleDebouncedEmitLocked()
                return
            }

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
            self.cancelAllPendingTeardownsLocked()

            for session in self.activeSessions.values {
                session.teardownSync()
            }
            self.activeSessions.removeAll()
            self.tapErrors.removeAll()
            self.permissionWarningApps.removeAll()

            self.reconcilePermissionStatusLocked(grantedFallback: false)
            self.emitAppsLocked(force: true)
        }
    }

    public func appUpdates() -> AsyncStream<[AudioApp]> {
        appBroadcaster.stream()
    }

    public func permissionStatusUpdates() -> AsyncStream<AudioPermissionStatus> {
        permissionBroadcaster.stream()
    }

    // MARK: - Queue-Confined System Listeners

    private func installSystemListenersLocked() throws {
        let outputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultOutputDeviceChangedLocked()
        }
        var outputAddress = CoreAudioHelpers.propertyAddress(
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        let outputStatus = AudioObjectAddPropertyListenerBlock(
            CoreAudioHelpers.systemObjectID,
            &outputAddress,
            stateQueue,
            outputListener
        )
        guard outputStatus == noErr else {
            throw CoreAudioError.osStatus(
                outputStatus,
                operation: "AudioObjectAddPropertyListenerBlock(kAudioHardwarePropertyDefaultOutputDevice)"
            )
        }
        defaultOutputListener = outputListener

        let restartListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleServiceRestartedLocked()
        }
        var restartAddress = CoreAudioHelpers.propertyAddress(
            selector: kAudioHardwarePropertyServiceRestarted
        )
        let restartStatus = AudioObjectAddPropertyListenerBlock(
            CoreAudioHelpers.systemObjectID,
            &restartAddress,
            stateQueue,
            restartListener
        )
        if restartStatus == noErr {
            serviceRestartedListener = restartListener
        } else {
            Self.logger.warning(
                "Could not register kAudioHardwarePropertyServiceRestarted listener: \(restartStatus)"
            )
        }
    }

    private func removeSystemListenersLocked() {
        if let listener = defaultOutputListener {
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

        if let listener = serviceRestartedListener {
            var address = CoreAudioHelpers.propertyAddress(
                selector: kAudioHardwarePropertyServiceRestarted
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                CoreAudioHelpers.systemObjectID,
                &address,
                stateQueue,
                listener
            )
            serviceRestartedListener = nil
        }

        removeOutputDeviceListenerLocked()
    }

    private func installOutputDeviceListenerLocked() {
        removeOutputDeviceListenerLocked()
        guard let deviceID = currentOutputDeviceID,
              deviceID != CoreAudioHelpers.unknownObjectID else {
            return
        }
        var address = CoreAudioHelpers.propertyAddress(
            selector: kAudioDevicePropertyNominalSampleRate
        )
        guard CoreAudioHelpers.hasProperty(deviceID, address: address) else {
            return
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleSampleRateRebuildLocked()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            deviceID,
            &address,
            stateQueue,
            listener
        )
        if status == noErr {
            observedOutputDeviceID = deviceID
            sampleRateListener = listener
        } else {
            Self.logger.warning("Could not register nominal sample rate listener for device \(deviceID): \(status)")
        }
    }

    private func removeOutputDeviceListenerLocked() {
        guard let deviceID = observedOutputDeviceID,
              let listener = sampleRateListener else {
            observedOutputDeviceID = nil
            sampleRateListener = nil
            return
        }
        var address = CoreAudioHelpers.propertyAddress(
            selector: kAudioDevicePropertyNominalSampleRate
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            deviceID,
            &address,
            stateQueue,
            listener
        )
        observedOutputDeviceID = nil
        sampleRateListener = nil
    }

    private func installWorkspaceObserversLocked() {
        guard workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let sleepToken = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.stateQueue.async { [weak self] in
                self?.handleSystemWillSleepLocked()
            }
        }
        let wakeToken = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.stateQueue.async { [weak self] in
                self?.scheduleWakeRebuildLocked(delay: Self.wakeRebuildDelay)
            }
        }
        workspaceObservers = [sleepToken, wakeToken]
    }

    private func removeWorkspaceObserversLocked() {
        guard !workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func cancelWakeAndSampleRateWorkLocked() {
        pendingWakeRebuildWorkItem?.cancel()
        pendingWakeRebuildWorkItem = nil
        pendingSampleRateRebuildWorkItem?.cancel()
        pendingSampleRateRebuildWorkItem = nil
    }

    private func handleSystemWillSleepLocked() {
        guard isStarted else { return }
        cancelWakeAndSampleRateWorkLocked()
        cancelAllPendingTeardownsLocked()
    }

    private func scheduleWakeRebuildLocked(delay: DispatchTimeInterval) {
        guard isStarted else { return }
        pendingWakeRebuildWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingWakeRebuildWorkItem = nil
            self.rebuildActiveTapsLocked(refreshOutputDevice: true, refreshProcesses: true)
        }
        pendingWakeRebuildWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleSampleRateRebuildLocked() {
        guard isStarted else { return }
        pendingSampleRateRebuildWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSampleRateRebuildWorkItem = nil
            self.rebuildActiveTapsLocked(refreshOutputDevice: false, refreshProcesses: false)
        }
        pendingSampleRateRebuildWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + Self.sampleRateRebuildDelay, execute: item)
    }

    private func rebuildActiveTapsLocked(refreshOutputDevice: Bool, refreshProcesses: Bool) {
        guard isStarted else { return }

        if refreshOutputDevice {
            let latestOutput = defaultOutputProvider()
            let outputChanged = latestOutput?.deviceID != currentOutputDeviceID ||
                latestOutput?.uid != currentOutputDeviceUID
            currentOutputDeviceID = latestOutput?.deviceID
            currentOutputDeviceUID = latestOutput?.uid
            if outputChanged && !skipSystemMonitorForTesting {
                installOutputDeviceListenerLocked()
            }
        }

        cancelAllPendingTeardownsLocked()
        for session in activeSessions.values {
            session.teardownSync()
        }
        activeSessions.removeAll()
        permissionWarningApps.removeAll()
        tapErrors.removeAll()

        if refreshProcesses {
            processMonitor?.refreshNow()
        }

        reconcileAllSessionsLocked()
        reconcilePermissionStatusLocked(grantedFallback: false)
        emitAppsLocked(force: true)
    }

    internal func simulateProcessesForTesting(_ processes: [DiscoveredAudioProcess]) {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            handleProcessUpdateLocked(processes)
        }
    }

    internal func triggerDefaultOutputChangedForTesting() {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            handleDefaultOutputDeviceChangedLocked()
        }
    }

    internal func triggerNominalSampleRateChangedForTesting() {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            rebuildActiveTapsLocked(refreshOutputDevice: false, refreshProcesses: false)
        }
    }

    internal func triggerSystemDidWakeForTesting() {
        CoreAudioHelpers.syncOnQueue(stateQueue, key: stateQueueKey) {
            rebuildActiveTapsLocked(refreshOutputDevice: true, refreshProcesses: false)
        }
    }

    private func handleServiceRestartedLocked() {
        guard isStarted else { return }
        Self.logger.warning("CoreAudio HAL service restarted; re-establishing monitor and active taps.")

        cancelWakeAndSampleRateWorkLocked()
        cancelAllPendingTeardownsLocked()
        for session in activeSessions.values {
            session.teardownSync()
        }
        activeSessions.removeAll()
        permissionWarningApps.removeAll()
        tapErrors.removeAll()
        reconcilePermissionStatusLocked(grantedFallback: false)

        if let output = defaultOutputProvider() {
            currentOutputDeviceID = output.deviceID
            currentOutputDeviceUID = output.uid
        } else {
            currentOutputDeviceID = nil
            currentOutputDeviceUID = nil
        }

        if !skipSystemMonitorForTesting {
            removeSystemListenersLocked()
            try? installSystemListenersLocked()
            installOutputDeviceListenerLocked()
        }

        processMonitor?.stop()
        if !skipSystemMonitorForTesting {
            let monitor = ProcessMonitor { [weak self] processes in
                self?.enqueueProcessUpdate(processes)
            }
            do {
                try monitor.start()
                processMonitor = monitor
            } catch {
                Self.logger.error("Failed to restart ProcessMonitor after HAL reset: \(error.localizedDescription, privacy: .public)")
                processMonitor = nil
            }
        }

        emitAppsLocked(force: true)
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
            cancelPendingTeardownLocked(forAppID: terminatedID)
            if let session = activeSessions.removeValue(forKey: terminatedID) {
                session.teardownSync()
            }
            permissionWarningApps.removeValue(forKey: terminatedID)
            tapErrors.removeValue(forKey: terminatedID)
        }

        let staleErrorIDs = tapErrors.keys.filter { !activeIDs.contains($0) }
        for staleID in staleErrorIDs {
            tapErrors.removeValue(forKey: staleID)
        }

        desiredStates = desiredStates.filter { key, state in
            activeIDs.contains(key) || state.requiresTap
        }

        reconcileAllSessionsLocked()
        reconcilePermissionStatusLocked(grantedFallback: false)
        emitAppsLocked(force: false)
    }

    private func handleDefaultOutputDeviceChangedLocked() {
        guard isStarted else { return }

        let latestOutput = defaultOutputProvider()
        if latestOutput?.deviceID == currentOutputDeviceID,
           latestOutput?.uid == currentOutputDeviceUID {
            return
        }

        rebuildActiveTapsLocked(refreshOutputDevice: true, refreshProcesses: false)
    }

    private func reconcileAllSessionsLocked() {
        for process in discoveredProcesses {
            reconcileSessionLocked(for: process)
        }
    }

    private func reconcileSessionLocked(for process: DiscoveredAudioProcess) {
        let desired = desiredStates[process.id] ?? DesiredState()

        guard isStarted else {
            cancelPendingTeardownLocked(forAppID: process.id)
            if let existing = activeSessions.removeValue(forKey: process.id) {
                existing.teardownSync()
            }
            permissionWarningApps.removeValue(forKey: process.id)
            tapErrors.removeValue(forKey: process.id)
            return
        }

        if !desired.requiresTap {
            tapErrors.removeValue(forKey: process.id)
            permissionWarningApps.removeValue(forKey: process.id)
            reconcilePermissionStatusLocked(grantedFallback: false)
            if let existing = activeSessions[process.id] {
                // Immediately pass unity audio lock-free and debounce teardown to avoid glitches while scrubbing across 100%.
                existing.setGain(GainLimits.unity)
                existing.setMuted(false)
                existing.updateRunningOutput(process.isRunningOutput)
                scheduleDebouncedTeardownLocked(forAppID: process.id)
            }
            return
        }

        cancelPendingTeardownLocked(forAppID: process.id)

        if let existing = activeSessions[process.id] {
            if existing.processObjectIDs == process.processObjectIDs {
                existing.setGain(desired.gain)
                existing.setMuted(desired.isMuted)
                existing.updateRunningOutput(process.isRunningOutput)
                tapErrors.removeValue(forKey: process.id)
                return
            }
            // Process object list changed (e.g. browser helper spawned); rebuild tap cleanly.
            activeSessions.removeValue(forKey: process.id)
            existing.teardownSync()
        }

        if currentOutputDeviceUID == nil,
           let output = defaultOutputProvider() {
            currentOutputDeviceID = output.deviceID
            currentOutputDeviceUID = output.uid
            if !skipSystemMonitorForTesting {
                installOutputDeviceListenerLocked()
            }
        }

        guard let outputUID = currentOutputDeviceUID else {
            let message = CoreAudioError.missingDefaultOutputDevice.localizedDescription
            tapErrors[process.id] = message
            Self.logger.error("Tap unavailable for \(process.name, privacy: .public): \(message, privacy: .public)")
            return
        }

        do {
            let session = try sessionFactory(
                process,
                currentOutputDeviceID,
                outputUID,
                desired.gain,
                desired.isMuted,
                { [weak self] status in
                    self?.enqueuePermissionUpdate(forAppID: process.id, status: status)
                }
            )
            activeSessions[process.id] = session
            tapErrors.removeValue(forKey: process.id)
        } catch {
            let message = error.localizedDescription
            tapErrors[process.id] = message
            Self.logger.error(
                "Failed to activate Process Tap for \(process.name, privacy: .public): \(message, privacy: .public)"
            )
        }
    }

    private func scheduleDebouncedTeardownLocked(forAppID appID: String) {
        guard pendingTeardowns[appID] == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingTeardowns.removeValue(forKey: appID)
            let desired = self.desiredStates[appID] ?? DesiredState()
            guard !desired.requiresTap else { return }
            if let session = self.activeSessions.removeValue(forKey: appID) {
                session.teardownSync()
                self.permissionWarningApps.removeValue(forKey: appID)
                self.reconcilePermissionStatusLocked(grantedFallback: false)
                self.emitAppsLocked(force: false)
            }
        }
        pendingTeardowns[appID] = workItem
        stateQueue.asyncAfter(deadline: .now() + Self.teardownDebounceSeconds, execute: workItem)
    }

    private func cancelPendingTeardownLocked(forAppID appID: String) {
        pendingTeardowns.removeValue(forKey: appID)?.cancel()
    }

    private func cancelAllPendingTeardownsLocked() {
        for item in pendingTeardowns.values {
            item.cancel()
        }
        pendingTeardowns.removeAll()
    }

    private func enqueuePermissionUpdate(
        forAppID appID: String,
        status: AudioPermissionStatus
    ) {
        stateQueue.async { [weak self] in
            guard let self, self.isStarted, self.activeSessions[appID] != nil else { return }

            switch status {
            case .granted:
                self.permissionWarningApps.removeValue(forKey: appID)
                self.reconcilePermissionStatusLocked(grantedFallback: true)
            case .possiblyDenied(let appName):
                self.permissionWarningApps[appID] = appName
                self.reconcilePermissionStatusLocked(grantedFallback: false)
            case .unknown:
                break
            }

            self.emitAppsLocked(force: false)
        }
    }

    private func reconcilePermissionStatusLocked(grantedFallback: Bool) {
        if let activeWarning = permissionWarningApps.sorted(by: { $0.key < $1.key }).first {
            updatePermissionStatusLocked(.possiblyDenied(appName: activeWarning.value))
            return
        }
        if grantedFallback {
            updatePermissionStatusLocked(.granted)
        } else if case .possiblyDenied = lastPermissionStatus {
            updatePermissionStatusLocked(.unknown)
        }
    }

    private func updatePermissionStatusLocked(_ status: AudioPermissionStatus) {
        guard status != lastPermissionStatus else { return }
        lastPermissionStatus = status
        permissionBroadcaster.send(status)
    }

    private func scheduleDebouncedEmitLocked() {
        pendingEmitWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingEmitWorkItem = nil
            self.emitAppsLocked(force: false)
        }
        pendingEmitWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + Self.emitDebounceDelay, execute: item)
    }

    private func emitAppsLocked(force: Bool) {
        pendingEmitWorkItem?.cancel()
        pendingEmitWorkItem = nil
        let apps: [AudioApp] = discoveredProcesses.compactMap { process in
            let desired = desiredStates[process.id] ?? DesiredState()
            let hasActiveSession = activeSessions[process.id] != nil
            let hasError = tapErrors[process.id] != nil
            guard process.isRunningOutput || hasActiveSession || desired.requiresTap || hasError else {
                return nil
            }
            return AudioApp(
                id: process.id,
                pid: process.pid,
                processObjectIDs: process.processObjectIDs,
                name: process.name,
                bundleIdentifier: process.bundleIdentifier,
                isRunningOutput: process.isRunningOutput,
                gain: desired.gain,
                isMuted: desired.isMuted,
                isTapActive: hasActiveSession,
                permissionWarning: permissionWarningApps[process.id] != nil,
                tapError: tapErrors[process.id]
            )
        }

        let safariRunning = apps.contains {
            $0.bundleIdentifier == "com.apple.Safari" && $0.isRunningOutput
        }
        if safariRunning != lastSafariRunningOutput {
            lastSafariRunningOutput = safariRunning
            onSafariAudioRunningChanged?(safariRunning)
        }

        if force || apps != appBroadcaster.currentValue {
            appBroadcaster.send(apps)
        }
    }
}
