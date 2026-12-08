import AppKit
import Carbon

final class HotKeyManager {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var signature = EventHotKeyID(signature: 0x5343_4c50, id: 1)
    var toggle: () -> Void = {}
    private var active: (UInt32, UInt32)?
    init() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
                guard status == noErr, key.signature == 0x5343_4c50, key.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                Unmanaged<HotKeyManager>.fromOpaque(context).takeUnretainedValue().toggle()
                return noErr
            }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    func update(code: UInt32, mods: UInt32, excluded: Bool) throws {
        if excluded {
            clear()
            return
        }
        if let active, active.0 == code && active.1 == mods { return }
        clear()
        let status = RegisterEventHotKey(code, mods, signature, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr else { throw ClipError("快捷键注册失败（\(status)），请在设置中更换组合键") }
        active = (code, mods)
    }
    private func clear() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        active = nil
    }
    deinit {
        clear()
        if let handler { RemoveEventHandler(handler) }
    }
}
