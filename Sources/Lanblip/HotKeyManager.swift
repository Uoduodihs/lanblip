import Carbon
import Foundation

@MainActor
final class HotKeyManager {
    struct Binding {
        let id: UInt32
        let keyCode: UInt32
        let modifiers: UInt32
        let onTrigger: @MainActor () -> Void
    }

    private nonisolated(unsafe) var hotKeyRefs: [EventHotKeyRef] = []
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var handlers: [UInt32: @MainActor () -> Void] = [:]
    private var currentBindings: [Binding] = []
    private var suspensionReasons: Set<String> = []

    private(set) var failedBindingIDs: Set<UInt32> = []

    private var isSuspended: Bool {
        !suspensionReasons.isEmpty
    }

    private static let signature: OSType = 0x4C424C50 // 'LBLP'

    init(bindings: [Binding]) {
        installEventHandler()
        _ = reload(bindings: bindings)
    }

    @discardableResult
    func reload(bindings: [Binding]) -> Set<UInt32> {
        currentBindings = bindings
        unregisterAll()
        failedBindingIDs.removeAll()

        guard !isSuspended else {
            return failedBindingIDs
        }

        for binding in bindings {
            if !register(binding) {
                failedBindingIDs.insert(binding.id)
            }
        }
        return failedBindingIDs
    }

    /// Temporarily suspends global hotkeys (e.g. while recording a new shortcut in Settings
    /// or while the status bar menu is open and handling shortcuts via a local monitor).
    func setSuspended(_ suspended: Bool, reason: String = "default") {
        let wasSuspended = isSuspended
        if suspended {
            suspensionReasons.insert(reason)
        } else {
            suspensionReasons.remove(reason)
        }
        guard isSuspended != wasSuspended else { return }

        if isSuspended {
            unregisterAll()
        } else {
            failedBindingIDs.removeAll()
            for binding in currentBindings {
                if !register(binding) {
                    failedBindingIDs.insert(binding.id)
                }
            }
        }
    }

    private func installEventHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                return noErr
            }

            let id = hotKeyID.id
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    let handler = manager.handlers[id]
                    handler?()
                }
            } else {
                Task { @MainActor in
                    manager.handlers[id]?()
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
    }

    private func register(_ binding: Binding) -> Bool {
        guard eventHandlerRef != nil else { return false }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: binding.id)
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
            handlers[binding.id] = binding.onTrigger
            return true
        }
        return false
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }
}
