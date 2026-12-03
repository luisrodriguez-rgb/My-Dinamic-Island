import CoreAudio
import Foundation
import os

/// Errors thrown by CoreAudio property inspection and process-tap lifecycle operations.
public enum CoreAudioError: Error, LocalizedError, Sendable, Equatable {
    case osStatus(OSStatus, operation: String)
    case unexpectedPropertySize(selector: AudioObjectPropertySelector, expected: Int, actual: Int)
    case missingDefaultOutputDevice
    case missingDeviceUID(AudioDeviceID)
    case tapCreationFailed(OSStatus)
    case aggregateDeviceCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case ioProcStartFailed(OSStatus)
    case gainStateAllocationFailed
    case unsupportedOSVersion
    case unsupportedStreamFormat(scope: String)

    public var errorDescription: String? {
        switch self {
        case let .osStatus(status, operation):
            return "\(operation) failed with OSStatus \(status) (\(CoreAudioHelpers.formatOSStatus(status)))"
        case let .unexpectedPropertySize(selector, expected, actual):
            return "Unexpected size for property '\(CoreAudioHelpers.fourCC(selector))': expected \(expected) bytes, got \(actual)"
        case .missingDefaultOutputDevice:
            return "No default audio output device is currently available."
        case let .missingDeviceUID(deviceID):
            return "Unable to resolve persistent UID for AudioDeviceID \(deviceID)."
        case let .tapCreationFailed(status):
            return "AudioHardwareCreateProcessTap failed with OSStatus \(status) (\(CoreAudioHelpers.formatOSStatus(status)))"
        case let .aggregateDeviceCreationFailed(status):
            return "AudioHardwareCreateAggregateDevice failed with OSStatus \(status) (\(CoreAudioHelpers.formatOSStatus(status)))"
        case let .ioProcCreationFailed(status):
            return "AudioDeviceCreateIOProcIDWithBlock failed with OSStatus \(status) (\(CoreAudioHelpers.formatOSStatus(status)))"
        case let .ioProcStartFailed(status):
            return "AudioDeviceStart failed with OSStatus \(status) (\(CoreAudioHelpers.formatOSStatus(status)))"
        case .gainStateAllocationFailed:
            return "Failed to allocate native atomic gain state."
        case .unsupportedOSVersion:
            return "CoreAudio process tapping requires macOS 14.2 or newer."
        case let .unsupportedStreamFormat(scope):
            return "Unsupported \(scope) audio format: expected 32-bit native-endian Float Linear PCM."
        }
    }
}

/// Low-level, leak-free CoreAudio property lookup and hardware query utilities.
enum CoreAudioHelpers {
    static let systemObjectID = AudioObjectID(kAudioObjectSystemObject)
    static let unknownObjectID = AudioObjectID(kAudioObjectUnknown)

    static func propertyAddress(
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
    }

    static func hasProperty(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress
    ) -> Bool {
        var mutableAddress = address
        return AudioObjectHasProperty(objectID, &mutableAddress)
    }

    static func getPropertyDataSize(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress
    ) throws -> UInt32 {
        var size: UInt32 = 0
        var mutableAddress = address
        let status = AudioObjectGetPropertyDataSize(
            objectID,
            &mutableAddress,
            0,
            nil,
            &size
        )
        guard status == noErr else {
            throw CoreAudioError.osStatus(
                status,
                operation: "AudioObjectGetPropertyDataSize(\(fourCC(address.mSelector)))"
            )
        }
        return size
    }

    /// Reads a fixed-size scalar CoreAudio property (`UInt32`, `pid_t`, `AudioObjectID`, `AudioDeviceID`, etc.).
    static func getPropertyData<T>(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        as type: T.Type = T.self
    ) throws -> T {
        let expectedSize = MemoryLayout<T>.size
        var size = UInt32(expectedSize)
        var mutableAddress = address

        return try withUnsafeTemporaryAllocation(
            byteCount: expectedSize,
            alignment: MemoryLayout<T>.alignment
        ) { rawBuffer in
            guard let base = rawBuffer.baseAddress else {
                throw CoreAudioError.unexpectedPropertySize(
                    selector: address.mSelector,
                    expected: expectedSize,
                    actual: 0
                )
            }
            let status = AudioObjectGetPropertyData(
                objectID,
                &mutableAddress,
                0,
                nil,
                &size,
                base
            )
            guard status == noErr else {
                throw CoreAudioError.osStatus(
                    status,
                    operation: "AudioObjectGetPropertyData(\(fourCC(address.mSelector)))"
                )
            }
            guard Int(size) == expectedSize else {
                throw CoreAudioError.unexpectedPropertySize(
                    selector: address.mSelector,
                    expected: expectedSize,
                    actual: Int(size)
                )
            }
            return base.load(as: T.self)
        }
    }

    /// Reads a variable-length array CoreAudio property (e.g. `[AudioObjectID]`).
    static func getPropertyDataArray<T>(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        as elementType: T.Type = T.self
    ) throws -> [T] {
        let reportedSize = try getPropertyDataSize(objectID, address: address)
        let stride = MemoryLayout<T>.stride
        guard reportedSize > 0, stride > 0 else {
            return []
        }

        let capacity = Int(reportedSize) / stride
        guard capacity > 0 else {
            return []
        }

        var actualSize = reportedSize
        var mutableAddress = address
        return try Array<T>(unsafeUninitializedCapacity: capacity) { buffer, initializedCount in
            guard let baseAddress = buffer.baseAddress else {
                initializedCount = 0
                return
            }
            let status = AudioObjectGetPropertyData(
                objectID,
                &mutableAddress,
                0,
                nil,
                &actualSize,
                baseAddress
            )
            guard status == noErr else {
                initializedCount = 0
                throw CoreAudioError.osStatus(
                    status,
                    operation: "AudioObjectGetPropertyDataArray(\(fourCC(address.mSelector)))"
                )
            }
            initializedCount = Swift.min(capacity, Int(actualSize) / stride)
        }
    }

    /// Reads a CFString property via `Unmanaged<CFString>` + `.takeRetainedValue()` to guarantee zero leaks or over-releases.
    static func getPropertyString(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress
    ) throws -> String? {
        var unmanagedString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var mutableAddress = address

        let status = withUnsafeMutablePointer(to: &unmanagedString) { pointer in
            AudioObjectGetPropertyData(
                objectID,
                &mutableAddress,
                0,
                nil,
                &size,
                pointer
            )
        }
        guard status == noErr else {
            throw CoreAudioError.osStatus(
                status,
                operation: "AudioObjectGetPropertyData(CFString:\(fourCC(address.mSelector)))"
            )
        }
        return unmanagedString?.takeRetainedValue() as String?
    }

    static func defaultOutputDeviceID() throws -> AudioDeviceID {
        let deviceID = try getPropertyData(
            systemObjectID,
            address: propertyAddress(selector: kAudioHardwarePropertyDefaultOutputDevice),
            as: AudioDeviceID.self
        )
        guard deviceID != unknownObjectID else {
            throw CoreAudioError.missingDefaultOutputDevice
        }
        return deviceID
    }

    static func deviceUID(for deviceID: AudioDeviceID) throws -> String {
        guard let uid = try getPropertyString(
            deviceID,
            address: propertyAddress(selector: kAudioDevicePropertyDeviceUID)
        ), !uid.isEmpty else {
            throw CoreAudioError.missingDeviceUID(deviceID)
        }
        return uid
    }

    static func defaultOutputDeviceUID() throws -> (deviceID: AudioDeviceID, uid: String) {
        let deviceID = try defaultOutputDeviceID()
        let uid = try deviceUID(for: deviceID)
        return (deviceID, uid)
    }

    /// Translates a persistent device UID to its current `AudioDeviceID`.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = propertyAddress(selector: kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier: CFString = uid as CFString
        var deviceID = unknownObjectID
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &qualifier) { qualifierPtr in
            AudioObjectGetPropertyData(
                systemObjectID,
                &address,
                UInt32(MemoryLayout<CFString>.size),
                qualifierPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != unknownObjectID else {
            return nil
        }
        return deviceID
    }

    /// Returns the total number of audio buffers on the input scope of `deviceID`.
    /// On combo output+mic devices this is non-zero; output-only devices return `0`.
    static func inputBufferCount(for deviceID: AudioDeviceID) -> UInt32 {
        let address = propertyAddress(
            selector: kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput
        )
        guard hasProperty(deviceID, address: address),
              let byteCount = try? getPropertyDataSize(deviceID, address: address),
              Int(byteCount) >= MemoryLayout<UInt32>.size else {
            return 0
        }

        var size = byteCount
        var mutableAddress = address
        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(byteCount),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        let status = AudioObjectGetPropertyData(
            deviceID,
            &mutableAddress,
            0,
            nil,
            &size,
            rawBuffer
        )
        guard status == noErr, Int(size) >= MemoryLayout<UInt32>.size else {
            return 0
        }
        // Read only the leading UInt32 `mNumberBuffers` field (output-only devices return 4 or 8 bytes < sizeof(AudioBufferList)).
        return rawBuffer.load(as: UInt32.self)
    }

    /// Reads the `AudioStreamBasicDescription` for a device scope (e.g. input or output).
    static func streamFormat(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> AudioStreamBasicDescription? {
        let address = propertyAddress(
            selector: kAudioDevicePropertyStreamFormat,
            scope: scope
        )
        guard hasProperty(deviceID, address: address) else {
            return nil
        }
        return try? getPropertyData(
            deviceID,
            address: address,
            as: AudioStreamBasicDescription.self
        )
    }

    /// Returns true if `asbd` is native-endian 32-bit Float Linear PCM compatible with `CAtomicAudio`.
    static func isSupportedFloat32PCM(_ asbd: AudioStreamBasicDescription) -> Bool {
        let isPCM = asbd.mFormatID == kAudioFormatLinearPCM
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let is32Bit = asbd.mBitsPerChannel == 32
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        #if _endian(big)
        let isNativeEndian = isBigEndian
        #else
        let isNativeEndian = !isBigEndian
        #endif
        return isPCM && isFloat && is32Bit && isNativeEndian
    }

    /// Attempts to configure canonical 32-bit native-endian Float PCM virtual format on `deviceID` for `scope`.
    static func ensureCanonicalFloat32StreamFormat(
        for deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope,
        scopeLabel: String
    ) throws {
        guard let current = streamFormat(for: deviceID, scope: scope) else {
            return
        }
        if isSupportedFloat32PCM(current) {
            return
        }

        let channels = max(UInt32(1), current.mChannelsPerFrame)
        let isNonInterleaved = (current.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bytesPerFrame = isNonInterleaved
            ? UInt32(MemoryLayout<Float>.size)
            : UInt32(MemoryLayout<Float>.size) * channels
        var desired = AudioStreamBasicDescription(
            mSampleRate: current.mSampleRate > 0 ? current.mSampleRate : 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (isNonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0),
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var address = propertyAddress(
            selector: kAudioDevicePropertyStreamFormat,
            scope: scope
        )
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &desired
        )
        guard status == noErr,
              let updated = streamFormat(for: deviceID, scope: scope),
              isSupportedFloat32PCM(updated) else {
            throw CoreAudioError.unsupportedStreamFormat(scope: scopeLabel)
        }
    }

    /// Reads the `AudioStreamBasicDescription` produced by a Process Tap object.
    @available(macOS 14.2, *)
    static func tapFormat(for tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        let address = propertyAddress(selector: kAudioTapPropertyFormat)
        guard hasProperty(tapID, address: address) else {
            return nil
        }
        return try? getPropertyData(
            tapID,
            address: address,
            as: AudioStreamBasicDescription.self
        )
    }

    static func processObjectList() throws -> [AudioObjectID] {
        try getPropertyDataArray(
            systemObjectID,
            address: propertyAddress(selector: kAudioHardwarePropertyProcessObjectList),
            as: AudioObjectID.self
        )
    }

    static func fourCC(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
           let string = String(bytes: bytes, encoding: .ascii) {
            return string
        }
        return String(format: "0x%08X", value)
    }

    static func formatOSStatus(_ status: OSStatus) -> String {
        fourCC(UInt32(bitPattern: status))
    }

    /// Executes `work` synchronously on `queue` without deadlocking if already running on `queue`.
    static func syncOnQueue<T>(
        _ queue: DispatchQueue,
        key: DispatchSpecificKey<UInt8>,
        _ work: () throws -> T
    ) rethrows -> T {
        if DispatchQueue.getSpecific(key: key) != nil {
            return try work()
        }
        return try queue.sync(execute: work)
    }
}

/// Thread-safe multi-subscriber AsyncStream broadcaster that immediately emits the latest snapshot upon subscription.
final class StateBroadcaster<Value: Sendable>: @unchecked Sendable {
    private struct Box {
        var currentValue: Value
        var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    }

    private let lock: OSAllocatedUnfairLock<Box>

    init(initialValue: Value) {
        self.lock = OSAllocatedUnfairLock(initialState: Box(currentValue: initialValue))
    }

    deinit {
        let active = lock.withLock { box -> [AsyncStream<Value>.Continuation] in
            let list = Array(box.continuations.values)
            box.continuations.removeAll()
            return list
        }
        for continuation in active {
            continuation.finish()
        }
    }

    var currentValue: Value {
        lock.withLock { $0.currentValue }
    }

    func stream() -> AsyncStream<Value> {
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let snapshot = lock.withLock { box in
                box.continuations[subscriberID] = continuation
                return box.currentValue
            }
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                self?.removeSubscriber(id: subscriberID)
            }
        }
    }

    func send(_ value: Value) {
        let targets = lock.withLock { box -> [AsyncStream<Value>.Continuation] in
            box.currentValue = value
            return Array(box.continuations.values)
        }
        for continuation in targets {
            continuation.yield(value)
        }
    }

    private func removeSubscriber(id: UUID) {
        lock.withLock { box in
            _ = box.continuations.removeValue(forKey: id)
        }
    }
}
