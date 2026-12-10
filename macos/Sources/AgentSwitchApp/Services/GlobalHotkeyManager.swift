import Foundation
@preconcurrency import Carbon
import AppKit

public struct HotkeyPreset: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let label: String
    public let keyCode: UInt32
    public let modifiers: UInt32

    public static let presets: [HotkeyPreset] = [
        HotkeyPreset(id: "cmd-shift-a", label: "⌘⇧A", keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(cmdKey | shiftKey)),
        HotkeyPreset(id: "cmd-shift-s", label: "⌘⇧S", keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey)),
        HotkeyPreset(id: "opt-shift-a", label: "⌥⇧A", keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey | shiftKey)),
        HotkeyPreset(id: "ctrl-opt-a", label: "⌃⌥A", keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey)),
    ]
}

@MainActor
public final class GlobalHotkeyManager: ObservableObject {
    private static let enabledKey = "AgentSwitch.HotkeyEnabled"
    private static let presetIdKey = "AgentSwitch.HotkeyPresetId"

    @Published public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            reregister()
        }
    }

    @Published public var selectedPresetId: String {
        didSet {
            UserDefaults.standard.set(selectedPresetId, forKey: Self.presetIdKey)
            reregister()
        }
    }

    public var currentPreset: HotkeyPreset {
        HotkeyPreset.presets.first(where: { $0.id == selectedPresetId }) ?? HotkeyPreset.presets[0]
    }

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (@MainActor () -> Void)?

    public init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil {
            defaults.set(true, forKey: Self.enabledKey)
        }
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.selectedPresetId = defaults.string(forKey: Self.presetIdKey) ?? HotkeyPreset.presets[0].id
    }

    public func start(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
        installHandlerIfNeeded()
        reregister()
    }

    public func stop() {
        unregisterHotKey()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr, hotKeyID.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.onTrigger?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        if status != noErr {
            eventHandlerRef = nil
        }
    }

    private func reregister() {
        unregisterHotKey()
        guard isEnabled, onTrigger != nil else { return }

        let preset = currentPreset
        let hotKeyID = EventHotKeyID(signature: OSType(0x41475357), id: 1) // 'AGSW'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            preset.keyCode,
            preset.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            self.hotKeyRef = ref
        }
    }

    private func unregisterHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }
}
