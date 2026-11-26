//
//  HotkeyManager.swift
//  AltTab
//
//  The Cmd+Tab override + session input. Two inputs:
//    (a) Carbon RegisterEventHotKey for Cmd+Tab — the initial trigger AND every forward cycle while Cmd
//        stays held (re-fires on each Tab press; needs no Accessibility permission itself).
//    (b) A CGEventTap (background run-loop thread) watching .flagsChanged (Cmd RELEASE = commit; while a
//        session is up, a Shift DOWN-edge = step backward one) and .keyDown (Esc cancels; left/right
//        move the selection). The tap handles these keys even though our panel is non-activating.
//

import Cocoa
import Carbon.HIToolbox
import os

// MARK: - Session interface (implemented by SwitcherController; @MainActor).
@MainActor
protocol SwitcherSessionControlling: AnyObject {
    var isActive: Bool { get }
    func summonOrCycleForward()   // Cmd+Tab: first press summons (index 1 preselected), again cycles next
    func cycleBackward()          // Cmd+Shift: Shift tapped while the session is up → step back one
    func commit()                 // Cmd released → focus highlighted tile
    func cancel()                 // Esc
}

// MARK: - Carbon hotkey IDs.
private enum HotkeyID: UInt32 { case next = 1 }
private let kSignature: OSType = 0x416C_5462 // 'AlTb'

// MARK: - Background run-loop thread hosting the CGEventTap.
final class RunLoopThread: Thread, @unchecked Sendable {
    private(set) var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)

    init(name: String) {
        super.init()
        self.name = name
        self.qualityOfService = .userInteractive
        start()
        ready.wait() // block until runLoop is initialized
    }

    override func main() {
        runLoop = CFRunLoopGetCurrent()
        var ctx = CFRunLoopSourceContext()
        ctx.perform = { _ in }
        CFRunLoopAddSource(runLoop, CFRunLoopSourceCreate(nil, 0, &ctx), .commonModes)
        ready.signal()
        CFRunLoopRun()
    }
}

final class HotkeyManager {
    static let shared = HotkeyManager()

    /// Set once at startup. Its (main-actor-isolated) methods are only called from `Task { @MainActor }`.
    weak var session: SwitcherSessionControlling?

    /// Nonisolated mirror of session.isActive, so the event-tap callback can decide synchronously
    /// (on its background thread) whether to absorb switcher keys. Lock-guarded because it is WRITTEN on the main
    /// thread (SwitcherController.begin/end) and READ on the CGEventTap's background thread: a plain Bool
    /// would be a data race (no happens-before edge, and the compiler could hoist/cache the read).
    private let _sessionActive = OSAllocatedUnfairLock<Bool>(initialState: false)
    var sessionActive: Bool {
        get { _sessionActive.withLock { $0 } }
        set { _sessionActive.withLock { $0 = newValue } }
    }

    private static var eventTap: CFMachPort?
    private let tapThread = RunLoopThread(name: "dev.fusy.alttab.inputEvents")
    private var hotKeyRefs: [EventHotKeyRef?] = []
    private var hotKeyHandler: EventHandlerRef?

    private init() {}

    /// Call AFTER permissions resolve. Order: register hotkeys → install tap → disable native Cmd+Tab.
    func start(session: SwitcherSessionControlling) {
        self.session = session
        installCarbonHotkeys()
        installEventTap()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(onWake), name: NSWorkspace.didWakeNotification, object: nil)
        NativeCmdTab.disable()
    }

    // MARK: - (a) Carbon hotkey: Cmd+Tab (forward).
    // kEventHotKeyNoOptions lets the hotkey re-fire on each Tab press while Cmd stays held, so the
    // single hotkey drives both summon and forward cycling. (Backward is Cmd+Shift, handled in the tap.)
    private func installCarbonHotkeys() {
        let target = GetEventDispatcherTarget() // works without Accessibility
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: OSType(kEventHotKeyPressed))
        let handler: EventHandlerUPP = { _, _, _ -> OSStatus in
            Task { @MainActor in HotkeyManager.shared.session?.summonOrCycleForward() }
            return noErr
        }
        InstallEventHandler(target, handler, 1, &spec, nil, &hotKeyHandler)
        register(.next, keyCode: UInt32(kVK_Tab), mods: UInt32(cmdKey), target: target)
    }

    private func register(_ id: HotkeyID, keyCode: UInt32, mods: UInt32, target: EventTargetRef?) {
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: kSignature, id: id.rawValue)
        RegisterEventHotKey(keyCode, mods, hkID, target, UInt32(kEventHotKeyNoOptions), &ref)
        hotKeyRefs.append(ref)
    }

    // MARK: - (b) CGEventTap: modifiers and session keys.
    private func installEventTap() {
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, _ in
            switch type {
            case .flagsChanged:
                // Never absorb modifier events — the previously-focused app must still see them.
                let flags = event.flags
                if !flags.contains(.maskCommand) {
                    // Cmd released → commit the highlighted tile.
                    DispatchQueue.main.async {
                        guard let s = HotkeyManager.shared.session, s.isActive else { return }
                        s.commit()
                    }
                } else if HotkeyManager.shared.sessionActive, flags.contains(.maskShift) {
                    // Cmd still held + Shift now present. Gate on the keycode so ONLY the Shift key's own
                    // transition fires this (not another modifier changing while Shift happens to be held),
                    // which — together with flagsChanged having no key-repeat — makes each physical Shift
                    // tap step back exactly one. Cmd+Shift replaces the old Cmd+Shift+Tab.
                    let kc = event.getIntegerValueField(.keyboardEventKeycode)
                    if kc == Int64(kVK_Shift) || kc == Int64(kVK_RightShift) {
                        DispatchQueue.main.async {
                            guard let s = HotkeyManager.shared.session, s.isActive else { return }
                            s.cycleBackward()
                        }
                    }
                }
            case .keyDown:
                guard HotkeyManager.shared.sessionActive else { break }
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                switch keyCode {
                case Int64(kVK_Escape):
                    DispatchQueue.main.async { HotkeyManager.shared.session?.cancel() }
                    return nil
                case Int64(kVK_LeftArrow), Int64(kVK_RightArrow):
                    guard event.flags.contains(.maskCommand) else { break }
                    DispatchQueue.main.async {
                        guard let s = HotkeyManager.shared.session, s.isActive else { return }
                        if keyCode == Int64(kVK_LeftArrow) {
                            s.cycleBackward()
                        } else {
                            s.summonOrCycleForward()
                        }
                    }
                    return nil
                default:
                    break
                }
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                // The OS silently kills the tap (callback too slow / secure input). Without it Cmd-release
                // never commits — the #1 "switcher stopped working" cause, so always log the occurrence.
                Log.hotkeys.error("event tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public) — re-enabling")
                if let tap = HotkeyManager.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }
        // .defaultTap lets us absorb switcher keys before they reach the foreground app.
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: nil) else {
            Log.hotkeys.error("failed to create event tap (Accessibility not granted?)")
            return
        }
        HotkeyManager.eventTap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(tapThread.runLoop, src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    // MARK: - Robustness.
    @objc private func onWake() {
        Log.hotkeys.log("system wake — checking event tap")
        reEnableTapIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.reEnableTapIfNeeded() }
    }

    func reEnableTapIfNeeded() {
        guard let tap = HotkeyManager.eventTap, !CGEvent.tapIsEnabled(tap: tap) else { return }
        Log.hotkeys.error("event tap found disabled — re-enabling")
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        for ref in hotKeyRefs { if let ref { UnregisterEventHotKey(ref) } }
        hotKeyRefs.removeAll()
        if let h = hotKeyHandler { RemoveEventHandler(h); hotKeyHandler = nil }
        if let tap = HotkeyManager.eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        NativeCmdTab.restore()
    }
}
