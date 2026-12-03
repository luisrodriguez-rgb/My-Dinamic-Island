import Carbon.HIToolbox
import Foundation
import os

/// Registers a global macOS hotkey (`⌃⌥M` — Control + Option + M) via Carbon `RegisterEventHotKey`.
/// Works across all Spaces and applications without requiring Accessibility permissions.
@MainActor
final class GlobalHotKeyManager {
    private static let logger = Logger(subsystem: "com.mysound.app", category: "HotKey")
    private static let hotKeySignature: OSType = 0x4D59_5344 // "MYSD"

    private final class WeakCallbackBox: @unchecked Sendable {
        weak var manager: GlobalHotKeyManager?

        init(manager: GlobalHotKeyManager) {
            self.manager = manager
        }
    }

    private struct UnsafeSendablePointer<T>: @unchecked Sendable {
        let value: T
    }

    private final class HandleStorage: @unchecked Sendable {
        var hotKeyRef: EventHotKeyRef?
        var eventHandlerRef: EventHandlerRef?
        var callbackBoxRef: Unmanaged<WeakCallbackBox>?

        deinit {
            let hk = hotKeyRef
            let eh = eventHandlerRef
            let box = callbackBoxRef
            hotKeyRef = nil
            eventHandlerRef = nil
            callbackBoxRef = nil

            if Thread.isMainThread {
                if let hk { UnregisterEventHotKey(hk) }
                if let eh { RemoveEventHandler(eh) }
                box?.release()
            } else if hk != nil || eh != nil || box != nil {
                let hkWrap = hk.map(UnsafeSendablePointer.init)
                let ehWrap = eh.map(UnsafeSendablePointer.init)
                let boxWrap = box.map(UnsafeSendablePointer.init)
                DispatchQueue.main.async {
                    if let h = hkWrap?.value { UnregisterEventHotKey(h) }
                    if let e = ehWrap?.value { RemoveEventHandler(e) }
                    boxWrap?.value.release()
                }
            }
        }

        @MainActor
        func unregister() {
            if let hotKeyRef {
                UnregisterEventHotKey(hotKeyRef)
                self.hotKeyRef = nil
            }
            if let eventHandlerRef {
                RemoveEventHandler(eventHandlerRef)
                self.eventHandlerRef = nil
            }
            if let callbackBoxRef {
                callbackBoxRef.release()
                self.callbackBoxRef = nil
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

        let box = WeakCallbackBox(manager: self)
        let retainedBox = Unmanaged.passRetained(box)
        handles.callbackBoxRef = retainedBox
        let boxPtr = retainedBox.toOpaque()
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

                let callbackBox = Unmanaged<WeakCallbackBox>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    callbackBox.manager?.onTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            boxPtr,
            &handlerRef
        )

        guard installStatus == noErr, let handlerRef else {
            Self.logger.error("Failed to install Carbon hotkey handler: \(installStatus)")
            handles.unregister()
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
