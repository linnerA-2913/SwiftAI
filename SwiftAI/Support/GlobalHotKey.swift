import AppKit
import Carbon.HIToolbox

/// 全局快捷键。
///
/// 使用 Carbon 的 `RegisterEventHotKey`，这是系统原生接口，且**不需要辅助功能权限**
/// （比 `NSEvent.addGlobalMonitorForEvents` 更适合做"唤起浮层"这类热键）。
final class GlobalHotKey {

    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerRef: EventHandlerRef?

    private var hotKeyRef: EventHotKeyRef?
    private let id: UInt32

    /// 注册一个全局热键。
    /// - Parameters:
    ///   - keyCode: `kVK_Space` 等虚拟键码。
    ///   - modifiers: Carbon 修饰键，如 `optionKey`、`cmdKey | shiftKey`。
    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        Self.installHandlerIfNeeded()

        let id = Self.nextID
        Self.nextID += 1

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x53495249) /* 'SIRI' */, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return nil }

        self.hotKeyRef = ref
        self.id = id
        Self.actions[id] = action
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        GlobalHotKey.actions[id] = nil
    }

    private static func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyCallback, 1, &spec, nil, &handlerRef)
    }

    fileprivate static func fire(id: UInt32) {
        actions[id]?()
    }
}

/// C 回调，在主线程被调用，因此可以安全地进入 MainActor。
private let hotKeyCallback: EventHandlerUPP = { _, event, _ in
    guard let event else { return OSStatus(eventNotHandledErr) }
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
    guard status == noErr else { return status }
    MainActor.assumeIsolated {
        GlobalHotKey.fire(id: hotKeyID.id)
    }
    return noErr
}
