import Carbon.HIToolbox
import Foundation
import os

/// Registers a global macOS hotkey (`⌃⌥M` — Control + Option + M) via Carbon `RegisterEventHotKey`.
/// Works across all Spaces and applications without requiring Accessibility permissions.
@MainActor
final class GlobalHotKeyManager {
    private static let logger = Logger(subsystem: "com.mysound.app", category: "HotKey")
    private static let hotKeySignature: OSType = 0x4D59_5344 // "MYSD"

    private final class HandleStorage: @unchecked Sendable {
        var hotKeyRef: EventHotKeyRef?
        var eventHandlerRef: EventHandlerRef?

        deinit {
            unregister()
        }

        func unregister() {
            if let hotKeyRef {
                UnregisterEventHotKey(hotKeyRef)
                self.hotKeyRef = nil
            }
            if let eventHandlerRef {
                RemoveEventHandler(eventHandlerRef)
                self.eventHandlerRef = nil
            }
        }
    }

    private let handles = HandleStorage()
    private let onTrigger: @MainActor () -> Void

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
    }

    func register() {
        guard handles.hotKeyRef == nil else { return }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr,
                      hotKeyID.signature == GlobalHotKeyManager.hotKeySignature,
                      hotKeyID.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }

                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.onTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPtr,
            &handlerRef
        )

        guard installStatus == noErr, let handlerRef else {
            Self.logger.error("Failed to install Carbon hotkey handler: \(installStatus)")
            return
        }
        handles.eventHandlerRef = handlerRef

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: 1)
        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_M),
            UInt32(controlKey | optionKey),
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &registeredRef
        )
        guard registerStatus == noErr, let registeredRef else {
            Self.logger.error("Failed to register global hotkey Ctrl+Opt+M: \(registerStatus)")
            handles.unregister()
            return
        }
        handles.hotKeyRef = registeredRef
    }

    func unregister() {
        handles.unregister()
    }
}
