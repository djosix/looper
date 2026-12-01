import Foundation
import os

struct LearnTarget: Equatable {
    var action: ControlAction
    var gesture: Gesture
}

/// Turns key / MIDI / mouse events into actions. Press actions go straight to the engine queue
/// from whatever thread the event arrived on (MIDI thread for pedals) to keep timing tight;
/// long-press timers, learn results and non-engine actions are handled on the main thread.
final class ControlRouter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var bindings: [ControlBinding] = []
    private var learn: LearnTarget?
    private var ccLast: [Int: UInt8] = [:]               // MIDI thread only
    private var holdTimers: [Trigger: DispatchWorkItem] = [:]   // main thread only
    private var heldDown: Set<Trigger> = []              // main thread only

    let queue: CommandQueue
    var holdSeconds: Double = 0.6

    /// main thread callbacks
    var onLearned: ((ControlBinding) -> Void)?
    var onUIAction: ((ControlAction) -> Void)?
    var onContinuous: ((ControlAction, Float) -> Void)?
    var onMIDIActivity: ((MIDIMessage) -> Void)?

    init(queue: CommandQueue) {
        self.queue = queue
    }

    func setBindings(_ b: [ControlBinding]) {
        lock.withLock { bindings = b }
    }

    func setLearnTarget(_ t: LearnTarget?) {
        lock.withLock { learn = t }
    }

    // MARK: - Dispatch

    func perform(_ action: ControlAction, hostTime: UInt64, viaHold: Bool = false) {
        if let cmd = action.kind.engineCommand {
            queue.push(EngineCommand(kind: cmd, track: action.track, hostTime: hostTime, viaHold: viaHold))
        } else if !action.kind.isContinuous {
            onMain { self.onUIAction?(action) }
        }
    }

    private func onMain(_ f: @escaping () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.async(execute: f) }
    }

    /// Returns the learned binding if a learn target was armed (the event is consumed).
    private func tryLearn(_ trigger: Trigger) -> ControlBinding? {
        lock.withLock {
            guard let t = learn else { return nil }
            if t.action.kind.isContinuous && !trigger.isCC { return nil }
            if t.gesture == .hold && trigger.isMIDI, case .program = trigger { return nil }
            learn = nil
            return ControlBinding(trigger: trigger, gesture: t.gesture, action: t.action)
        }
    }

    private var isLearning: Bool { lock.withLock { learn != nil } }

    private func matches(_ trigger: Trigger) -> [ControlBinding] {
        lock.withLock { bindings.filter { $0.trigger == trigger } }
    }

    /// Generic press. Fires press bindings now and arms hold bindings.
    @discardableResult
    func triggerDown(_ trigger: Trigger, hostTime: UInt64, allowHold: Bool = true,
                     filter: (ControlBinding) -> Bool = { _ in true }) -> Bool {
        if let learned = tryLearn(trigger) {
            onMain { self.onLearned?(learned) }
            return true
        }
        if isLearning { return true }   // armed for a CC-only target: swallow other inputs
        let m = matches(trigger).filter { !$0.action.kind.isContinuous && filter($0) }
        if m.isEmpty { return false }
        for b in m where b.gesture == .press { perform(b.action, hostTime: hostTime) }
        let holds = m.filter { $0.gesture == .hold }
        if allowHold && !holds.isEmpty {
            onMain { self.armHold(trigger, holds, hostTime: hostTime) }
        }
        return true
    }

    func triggerUp(_ trigger: Trigger) {
        onMain {
            self.heldDown.remove(trigger)
            self.holdTimers.removeValue(forKey: trigger)?.cancel()
        }
    }

    private func armHold(_ trigger: Trigger, _ holds: [ControlBinding], hostTime: UInt64) {
        holdTimers[trigger]?.cancel()
        heldDown.insert(trigger)
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.heldDown.contains(trigger) else { return }
            self.holdTimers.removeValue(forKey: trigger)
            // hostTime is the press-down time: lets the engine recognise "this press started the overdub"
            for b in holds { self.perform(b.action, hostTime: hostTime, viaHold: true) }
        }
        holdTimers[trigger] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + holdSeconds, execute: item)
    }

    // MARK: - Keyboard (main thread)

    func keyDown(code: UInt16, mods: UInt, isRepeat: Bool, hostTime: UInt64) -> Bool {
        let trig = Trigger.key(code: code, mods: mods & KeyNames.modsMask)
        if isRepeat { return !matches(trig).isEmpty || isLearning }
        return triggerDown(trig, hostTime: hostTime)
    }

    func keyUp(code: UInt16, mods: UInt) {
        // release regardless of modifier changes while the key was held
        let all = heldDown.filter { if case let .key(c, _) = $0 { return c == code } else { return false } }
        for t in all { triggerUp(t) }
        triggerUp(.key(code: code, mods: mods & KeyNames.modsMask))
    }

    // MARK: - MIDI (MIDI thread)

    func midi(_ m: MIDIMessage) {
        let msg = m
        DispatchQueue.main.async { self.onMIDIActivity?(msg) }
        switch m.kind {
        case .noteOn:
            triggerDown(.note(channel: m.channel, number: m.number), hostTime: m.hostTime)
        case .noteOff:
            triggerUp(.note(channel: m.channel, number: m.number))
        case .program:
            triggerDown(.program(channel: m.channel, number: m.number), hostTime: m.hostTime, allowHold: false)
        case .cc:
            handleCC(m)
        }
    }

    private func handleCC(_ m: MIDIMessage) {
        let trig = Trigger.cc(channel: m.channel, number: m.number)
        let key = Int(m.channel) << 8 | Int(m.number)
        let last = ccLast[key] ?? 0
        ccLast[key] = m.value
        let v = m.value

        // learning: continuous targets bind on any movement, buttons on the first message
        if let learned = tryLearn(trig) {
            DispatchQueue.main.async { self.onLearned?(learned) }
            return
        }
        let all = matches(trig)
        for b in all where b.action.kind.isContinuous {
            let value = Float(v) / 127
            let a = b.action
            DispatchQueue.main.async { self.onContinuous?(a, value) }
        }
        let buttons = all.filter { !$0.action.kind.isContinuous }
        if buttons.isEmpty { return }
        let changed = v != last
        let rising = v >= 64 && last < 64
        let falling = v < 64 && last >= 64
        for b in buttons where b.gesture == .press {
            if b.ccToggle ? changed : rising { perform(b.action, hostTime: m.hostTime) }
        }
        let holds = buttons.filter { $0.gesture == .hold && !$0.ccToggle }
        if rising && !holds.isEmpty {
            let host = m.hostTime
            DispatchQueue.main.async { self.armHold(trig, holds, hostTime: host) }
        } else if falling {
            triggerUp(trig)
        }
    }
}
