import CAtomicAudio
import CoreAudio
import Foundation
import MySoundCore
import os

/// Availability-neutral interface for managing an active per-app CoreAudio tap session.
protocol TapSessionManaging: AnyObject, Sendable {
    var processObjectIDs: [AudioObjectID] { get }
    func setGain(_ gain: Float)
    func setMuted(_ muted: Bool)
    func updateRunningOutput(_ running: Bool)
    func teardownSync()
}

/// Manages the full CoreAudio Process Tap + Private Aggregate Device + real-time IOProc lifecycle
/// for a single logical application on macOS 14.2+.
@available(macOS 14.2, *)
final class AppTapSession: TapSessionManaging, @unchecked Sendable {
    private enum PermissionReport: Equatable {
        case granted
        case possiblyDenied
    }

    private struct ControlState {
        var isRunningOutput: Bool
        var isDestroyed: Bool = false
    }

    private static let logger = Logger(subsystem: "com.mysound.app", category: "AppTapSession")
    private static let lifecycleQueueKey = DispatchSpecificKey<UInt8>()
    private static let lifecycleQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.mysound.audio.lifecycle", qos: .userInitiated)
        queue.setSpecific(key: lifecycleQueueKey, value: 1)
        return queue
    }()

    let appID: String
    let appName: String
    let processObjectIDs: [AudioObjectID]

    private let gainStatePtr: OpaquePointer
    private let controlLock: OSAllocatedUnfairLock<ControlState>
    private let onPermissionStateChange: @Sendable (AudioPermissionStatus) -> Void

    // Strictly confined to `AppTapSession.lifecycleQueue`.
    private var tapID: AudioObjectID = CoreAudioHelpers.unknownObjectID
    private var aggregateDeviceID: AudioObjectID = CoreAudioHelpers.unknownObjectID
    private var ioProcID: AudioDeviceIOProcID?
    private var isDeviceStarted = false
    private var isTornDown = false
    private var permissionTimer: DispatchSourceTimer?
    private var lastPermissionReport: PermissionReport?

    init(
        appID: String,
        appName: String,
        processObjectIDs: [AudioObjectID],
        outputDeviceID: AudioDeviceID? = nil,
        outputDeviceUID: String? = nil,
        initialGain: Float,
        initialMuted: Bool,
        isRunningOutput: Bool,
        onPermissionStateChange: @escaping @Sendable (AudioPermissionStatus) -> Void
    ) throws {
        guard !processObjectIDs.isEmpty else {
            throw CoreAudioError.tapCreationFailed(OSStatus(kAudioHardwareBadObjectError))
        }

        let clampedGain = GainLimits.clamp(initialGain)
        guard let allocatedPtr = mysound_gain_state_create(clampedGain) else {
            throw CoreAudioError.gainStateAllocationFailed
        }
        mysound_gain_state_set_muted(allocatedPtr, initialMuted)

        self.appID = appID
        self.appName = appName
        self.processObjectIDs = processObjectIDs
        self.gainStatePtr = allocatedPtr
        self.controlLock = OSAllocatedUnfairLock(
            initialState: ControlState(isRunningOutput: isRunningOutput)
        )
        self.onPermissionStateChange = onPermissionStateChange

        do {
            try CoreAudioHelpers.syncOnQueue(Self.lifecycleQueue, key: Self.lifecycleQueueKey) {
                try startTapPipelineLocked(
                    explicitOutputDeviceID: outputDeviceID,
                    explicitOutputUID: outputDeviceUID
                )
            }
        } catch {
            // Ensure partial CoreAudio objects and native state are fully released on setup failure.
            CoreAudioHelpers.syncOnQueue(Self.lifecycleQueue, key: Self.lifecycleQueueKey) {
                teardownLocked()
            }
            throw error
        }
    }

    deinit {
        CoreAudioHelpers.syncOnQueue(Self.lifecycleQueue, key: Self.lifecycleQueueKey) {
            teardownLocked()
        }
    }

    func setGain(_ gain: Float) {
        let clamped = GainLimits.clamp(gain)
        controlLock.withLock { state in
            guard !state.isDestroyed else { return }
            mysound_gain_state_set_gain(gainStatePtr, clamped)
        }
    }

    func setMuted(_ muted: Bool) {
        controlLock.withLock { state in
            guard !state.isDestroyed else { return }
            mysound_gain_state_set_muted(gainStatePtr, muted)
        }
    }

    func updateRunningOutput(_ running: Bool) {
        controlLock.withLock { state in
            state.isRunningOutput = running
        }
    }

    func teardownSync() {
        CoreAudioHelpers.syncOnQueue(Self.lifecycleQueue, key: Self.lifecycleQueueKey) {
            teardownLocked()
        }
    }

    // MARK: - Lifecycle Queue Operations

    private func startTapPipelineLocked(
        explicitOutputDeviceID: AudioDeviceID?,
        explicitOutputUID: String?
    ) throws {
        // 1. Describe the stereo mixdown tap for the app's process objects.
        let tapDescription = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        tapDescription.muteBehavior = .mutedWhenTapped
        tapDescription.isPrivate = true
        tapDescription.name = "MySound Tap - \(appName)"

        // 2. Create the CoreAudio process tap.
        var createdTapID = CoreAudioHelpers.unknownObjectID
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != CoreAudioHelpers.unknownObjectID else {
            throw CoreAudioError.tapCreationFailed(tapStatus)
        }
        self.tapID = createdTapID

        if let format = CoreAudioHelpers.tapFormat(for: createdTapID),
           !CoreAudioHelpers.isSupportedFloat32PCM(format) {
            throw CoreAudioError.unsupportedStreamFormat(scope: "tap")
        }

        // 3. Resolve default output device ID/UID and construct the private aggregate device dictionary.
        let resolvedOutput: (deviceID: AudioDeviceID, uid: String)
        if let explicitOutputDeviceID, let explicitOutputUID {
            resolvedOutput = (explicitOutputDeviceID, explicitOutputUID)
        } else if let explicitOutputUID {
            let translatedID = CoreAudioHelpers.deviceID(forUID: explicitOutputUID)
                ?? CoreAudioHelpers.unknownObjectID
            resolvedOutput = (translatedID, explicitOutputUID)
        } else {
            resolvedOutput = try CoreAudioHelpers.defaultOutputDeviceUID()
        }

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MySound Aggregate - \(appName)",
            kAudioAggregateDeviceUIDKey: "com.mysound.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: resolvedOutput.uid,
            kAudioAggregateDeviceClockDeviceKey: resolvedOutput.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: resolvedOutput.uid]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        // 4. Create the private aggregate device combining the output device and sub-tap.
        var createdAggregateID = CoreAudioHelpers.unknownObjectID
        let aggStatus = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary,
            &createdAggregateID
        )
        guard aggStatus == noErr, createdAggregateID != CoreAudioHelpers.unknownObjectID else {
            throw CoreAudioError.aggregateDeviceCreationFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        // Ensure both input (tap) and output streams use canonical 32-bit native-endian Float PCM.
        try CoreAudioHelpers.ensureCanonicalFloat32StreamFormat(
            for: createdAggregateID,
            scope: kAudioDevicePropertyScopeInput,
            scopeLabel: "aggregate input"
        )
        try CoreAudioHelpers.ensureCanonicalFloat32StreamFormat(
            for: createdAggregateID,
            scope: kAudioDevicePropertyScopeOutput,
            scopeLabel: "aggregate output"
        )

        // Skip any hardware input (microphone) buffers from combo devices so IOProc reads only the Process Tap.
        let hardwareInputBuffers = resolvedOutput.deviceID != CoreAudioHelpers.unknownObjectID
            ? CoreAudioHelpers.inputBufferCount(for: resolvedOutput.deviceID)
            : 0
        let aggregateInputBuffers = CoreAudioHelpers.inputBufferCount(for: createdAggregateID)
        if aggregateInputBuffers > hardwareInputBuffers {
            mysound_gain_state_set_input_buffer_offset(gainStatePtr, hardwareInputBuffers)
        } else if hardwareInputBuffers > 0 {
            Self.logger.warning(
                "Aggregate input buffers (\(aggregateInputBuffers)) did not exceed hardware input buffers (\(hardwareInputBuffers)) for \(self.appName, privacy: .public)"
            )
            mysound_gain_state_set_input_buffer_offset(gainStatePtr, aggregateInputBuffers)
        } else {
            mysound_gain_state_set_input_buffer_offset(gainStatePtr, 0)
        }

        // 5. Register the strictly real-time-safe IOProc block (captures ONLY the raw OpaquePointer).
        let statePtr = self.gainStatePtr
        var createdIOProcID: AudioDeviceIOProcID?
        let ioProcStatus = AudioDeviceCreateIOProcIDWithBlock(
            &createdIOProcID,
            createdAggregateID,
            nil
        ) { _, inInputData, _, outOutputData, _ in
            mysound_process_audio_buffers(statePtr, inInputData, outOutputData)
        }
        guard ioProcStatus == noErr, let validIOProcID = createdIOProcID else {
            throw CoreAudioError.ioProcCreationFailed(ioProcStatus)
        }
        self.ioProcID = validIOProcID

        // 6. Start real-time IO processing on the aggregate device.
        let startStatus = AudioDeviceStart(createdAggregateID, validIOProcID)
        guard startStatus == noErr else {
            throw CoreAudioError.ioProcStartFailed(startStatus)
        }
        self.isDeviceStarted = true

        schedulePermissionDetectorLocked()
    }

    private func schedulePermissionDetectorLocked() {
        let timer = DispatchSource.makeTimerSource(queue: Self.lifecycleQueue)
        timer.schedule(
            deadline: .now() + 1.5,
            repeating: 1.0,
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            self?.evaluatePermissionTelemetryLocked()
        }
        timer.resume()
        permissionTimer = timer
    }

    private func evaluatePermissionTelemetryLocked() {
        guard !isTornDown else { return }

        var callbacks: UInt64 = 0
        var nonZeroBuffers: UInt64 = 0
        mysound_gain_state_read_telemetry(gainStatePtr, &callbacks, &nonZeroBuffers)

        if nonZeroBuffers > 0 {
            if lastPermissionReport != .granted {
                lastPermissionReport = .granted
                onPermissionStateChange(.granted)
            }
            permissionTimer?.cancel()
            permissionTimer = nil
            return
        }

        let currentGain = mysound_gain_state_get_gain(gainStatePtr)
        let isMuted = mysound_gain_state_get_muted(gainStatePtr)
        let isRunningOutput = controlLock.withLock { $0.isRunningOutput }

        if callbacks >= 40, isRunningOutput, currentGain > 0.01, !isMuted {
            if lastPermissionReport != .possiblyDenied {
                lastPermissionReport = .possiblyDenied
                onPermissionStateChange(.possiblyDenied(appName: appName))
            }
        }
    }

    /// Strictly ordered, idempotent teardown executed exclusively on `lifecycleQueue`.
    private func teardownLocked() {
        guard !isTornDown else { return }
        isTornDown = true

        permissionTimer?.cancel()
        permissionTimer = nil

        // 1. Stop hardware IO before destroying IOProc.
        if isDeviceStarted,
           let activeIOProc = ioProcID,
           aggregateDeviceID != CoreAudioHelpers.unknownObjectID {
            _ = AudioDeviceStop(aggregateDeviceID, activeIOProc)
            isDeviceStarted = false
        }

        // 2. Destroy IOProc ID so the RT block can never execute again.
        if let activeIOProc = ioProcID,
           aggregateDeviceID != CoreAudioHelpers.unknownObjectID {
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, activeIOProc)
            ioProcID = nil
        }

        // 3. Destroy the private aggregate device.
        if aggregateDeviceID != CoreAudioHelpers.unknownObjectID {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = CoreAudioHelpers.unknownObjectID
        }

        // 4. Destroy the process tap.
        if tapID != CoreAudioHelpers.unknownObjectID {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = CoreAudioHelpers.unknownObjectID
        }

        // 5. Free native atomic gain state ONLY after steps 1–4 have completed.
        controlLock.withLock { state in
            state.isDestroyed = true
        }
        mysound_gain_state_destroy(gainStatePtr)
    }
}
