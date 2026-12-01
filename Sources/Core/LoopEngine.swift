import Foundation

@inline(__always) func pmod(_ a: Int, _ m: Int) -> Int {
    let r = a % m
    return r < 0 ? r + m : r
}

/// Realtime looper core. Everything in `process` runs on the audio thread:
/// no locks, no allocation, no Objective-C / Swift collection mutation.
///
/// Time model ("transport time" = output frame index):
///   output frame t is what the performer hears at physical time t.
///   Input frame j was captured while the performer heard output frame j - latency,
///   so the writer records input frame (t + latency) into transport time t.
final class LoopEngine {
    static let trackCount = 8
    static let historyFrames = 1 << 19
    static let maxFrames = 4096

    let sampleRate: Double
    let params: EngineParams
    let status: EngineStatus
    let queue: CommandQueue
    let tracks: [LoopTrack]
    let history: UnsafeMutablePointer<Float>
    let histMask = LoopEngine.historyFrames - 1
    var ticksPerSecond = HostClock.ticksPerSecond

    // device configuration (set while the audio unit is stopped)
    private(set) var inputCount = 0
    private(set) var outputCount = 0
    private(set) var deviceRoundTrip = 0
    private(set) var outputLatency = 0

    // transport
    private(set) var now = 0   // transport frame of the next buffer
    private(set) var cycleLen = 0
    private(set) var cycleOrigin = 0
    private var countInUntil = Int.min
    private(set) var selected = 0

    // per-callback cached settings
    private var latency = 0
    private var tolerance = 0
    private var minLoop = 0
    private var fastStep: Float = 0
    private var rampLen = 64
    private var curFrames = 256

    // mix buses
    private let mixL: UnsafeMutablePointer<Float>
    private let mixR: UnsafeMutablePointer<Float>
    private let clkL: UnsafeMutablePointer<Float>
    private let clkR: UnsafeMutablePointer<Float>
    private let monSeenL: UnsafeMutablePointer<Int>
    private let monSeenR: UnsafeMutablePointer<Int>

    // click synth
    private var clickEnv: Float = 0
    private var clickPhase: Float = 0
    private var clickInc: Float = 0
    private let clickDecay: Float

    init(sampleRate: Double, maxSeconds: Double, params: EngineParams, status: EngineStatus, queue: CommandQueue) {
        self.sampleRate = sampleRate
        self.params = params
        self.status = status
        self.queue = queue
        let cap = Int(maxSeconds * sampleRate)
        let xf = Int(0.004 * sampleRate)
        tracks = (0..<LoopEngine.trackCount).map { LoopTrack(index: $0, capacity: cap, xfade: xf) }
        guard let h = calloc(EngineStatus.maxInputs * LoopEngine.historyFrames, MemoryLayout<Float>.size) else {
            fatalError("out of memory")
        }
        history = h.assumingMemoryBound(to: Float.self)
        mixL = .allocate(capacity: LoopEngine.maxFrames)
        mixR = .allocate(capacity: LoopEngine.maxFrames)
        clkL = .allocate(capacity: LoopEngine.maxFrames)
        clkR = .allocate(capacity: LoopEngine.maxFrames)
        monSeenL = .allocate(capacity: LoopEngine.trackCount)
        monSeenR = .allocate(capacity: LoopEngine.trackCount)
        clickDecay = Float(exp(-1.0 / (0.025 * sampleRate)))
        rampLen = max(16, Int(0.003 * sampleRate))
        fastStep = 1 / Float(rampLen)
        status.sampleRate.store(Int(sampleRate), ordering: .relaxed)
    }

    deinit {
        free(history)
        mixL.deallocate(); mixR.deallocate(); clkL.deallocate(); clkR.deallocate()
        monSeenL.deallocate(); monSeenR.deallocate()
    }

    /// Call only while audio is stopped.
    func configure(inputCount: Int, outputCount: Int, roundTripFrames: Int, outputLatencyFrames: Int) {
        // clear only channels that may hold old input (untouched calloc pages stay unmapped)
        let used = self.inputCount
        if used > 0 { memset(history, 0, used * LoopEngine.historyFrames * MemoryLayout<Float>.size) }
        self.inputCount = min(inputCount, EngineStatus.maxInputs)
        self.outputCount = outputCount
        self.deviceRoundTrip = roundTripFrames
        self.outputLatency = outputLatencyFrames
    }

    // MARK: - Render

    func process(frames nIn: Int,
                 inputs: UnsafePointer<UnsafeMutablePointer<Float>>, inputCount ic: Int,
                 outputs: UnsafePointer<UnsafeMutablePointer<Float>>, outputCount oc: Int,
                 hostNow: UInt64) {
        let n = min(nIn, LoopEngine.maxFrames)
        let F = now
        curFrames = n
        refreshSettings(n)

        // 1. input -> history (+ input meters)
        let hp = F & histMask
        let first = min(n, LoopEngine.historyFrames - hp)
        let channels = min(ic, EngineStatus.maxInputs)
        for c in 0..<channels {
            let src = inputs[c]
            let dst = history + c * LoopEngine.historyFrames
            (dst + hp).update(from: src, count: first)
            if first < n { dst.update(from: src + first, count: n - first) }
            var pk: Float = 0
            for k in 0..<n { pk = max(pk, abs(src[k])) }
            status.inputPeaks[c].raise(pk)
        }

        // 2. commands
        while let cmd = queue.pop() { handle(cmd, hostNow: hostNow) }
        for tr in tracks where tr.phase == .recording && tr.recEndT == Int.max
            && F + n - tr.startT >= tr.capacity - 2 * LoopEngine.maxFrames {
            endRecording(tr, F, action: .recToPlay)   // memory limit reached
        }

        // 3. writers + undo jobs
        for tr in tracks {
            runWriter(tr, F: F, n: n)
            runJobs(tr)
        }

        // 4. mix
        mixL.update(repeating: 0, count: n)
        mixR.update(repeating: 0, count: n)
        clkL.update(repeating: 0, count: n)
        clkR.update(repeating: 0, count: n)
        mixMonitor(inputs: inputs, ic: channels, n: n)
        for tr in tracks { renderTrack(tr, F: F, n: n) }
        renderClick(F: F, n: n)

        // 5. outputs
        for c in 0..<oc { outputs[c].update(repeating: 0, count: nIn) }
        let mv = params.masterVolume.load()
        let ml = params.mainOutL.load(ordering: .relaxed)
        let mr = params.mainOutR.load(ordering: .relaxed)
        let cl = params.clickOutL.load(ordering: .relaxed)
        let cr = params.clickOutR.load(ordering: .relaxed)
        let clickToMain = cl < 0 || cl >= oc
        var pkL: Float = 0, pkR: Float = 0
        for k in 0..<n {
            var l = mixL[k] * mv
            var r = mixR[k] * mv
            if clickToMain { l += clkL[k]; r += clkR[k] }
            mixL[k] = l; mixR[k] = r
            pkL = max(pkL, abs(l)); pkR = max(pkR, abs(r))
        }
        if ml >= 0 && ml < oc { outputs[ml].update(from: mixL, count: n) }
        if mr >= 0 && mr < oc {
            if mr == ml { let o = outputs[mr]; for k in 0..<n { o[k] += mixR[k] } }
            else { outputs[mr].update(from: mixR, count: n) }
        }
        if !clickToMain {
            let o = outputs[cl]; for k in 0..<n { o[k] += clkL[k] }
            if cr >= 0 && cr < oc && cr != cl { let o2 = outputs[cr]; for k in 0..<n { o2[k] += clkR[k] } }
        }
        status.outPeakL.raise(pkL)
        status.outPeakR.raise(pkR)

        now = F + n
        publish()
    }

    private func refreshSettings(_ n: Int) {
        let off = Double(params.latencyOffsetMicros.load(ordering: .relaxed)) * sampleRate / 1e6
        latency = max(0, deviceRoundTrip + Int(off.rounded()))
        let tolMs = params.lateToleranceMs.load(ordering: .relaxed)
        tolerance = min(Int(Double(tolMs) * sampleRate / 1000), LoopEngine.historyFrames / 4)
        minLoop = max(Int(0.1 * sampleRate), latency + Int(0.004 * sampleRate) + 2 * n)
        if tracks.allSatisfy({ $0.phase == .empty }) && countInUntil == Int.min {
            cycleLen = 0   // keep in sync with tempo-mode changes while idle
        }
    }

    // MARK: - Commands

    private func pressTime(_ host: UInt64, hostNow: UInt64) -> Int {
        var age = 0.0
        if host != 0 && host < hostNow { age = Double(hostNow - host) / ticksPerSecond }
        age = min(age, 4.0)   // long-press commands carry the original press-down time
        return now - Int((age * sampleRate).rounded()) - outputLatency
    }

    private func handle(_ cmd: EngineCommand, hostNow: UInt64) {
        let T = pressTime(cmd.hostTime, hostNow: hostNow)
        let count = tracks.count
        switch cmd.kind {
        case .select:
            if cmd.track >= 0 && cmd.track < count { selected = cmd.track }
            return
        case .selectNext: selected = (selected + 1) % count; return
        case .selectPrev: selected = (selected + count - 1) % count; return
        case .allStartStop: allStartStop(T); return
        case .clearAll:
            for tr in tracks { clear(tr) }
            countInUntil = Int.min
            resetCycleIfIdle()
            return
        default: break
        }
        let idx = cmd.track < 0 ? selected : cmd.track
        guard idx >= 0 && idx < count else { return }
        let tr = tracks[idx]
        switch cmd.kind {
        case .primary: primary(tr, T)
        case .stop: stop(tr, T)
        case .mute:
            tr.muted.toggle()
            updateGate(tr, step: fastStep)
        case .undoRedo: undo(tr, T, viaHold: cmd.viaHold, op: .toggle)
        case .undo: undo(tr, T, viaHold: cmd.viaHold, op: .undo)
        case .redo:
            if tr.phase == .playing || tr.phase == .stopped || tr.phase == .waitPlay { tr.pushOp(.redo) }
        case .clear:
            clear(tr)
            resetCycleIfIdle()
        default: break
        }
    }

    private var syncOn: Bool { params.sync.load(ordering: .relaxed) }
    private var beatsPerCycle: Int {
        max(1, params.beatsPerBar.load(ordering: .relaxed)) * max(1, params.barsPerCycle.load(ordering: .relaxed))
    }

    private func fixedCycleFrames() -> Int {
        let bpm = max(20.0, Double(params.bpmMilli.load(ordering: .relaxed)) / 1000)
        return Int((60.0 / bpm * Double(beatsPerCycle) * sampleRate).rounded())
    }

    private func transportActive(except: LoopTrack?) -> Bool {
        if now < countInUntil { return true }
        for tr in tracks where tr !== except {
            switch tr.phase {
            case .waitRec, .recording, .playing, .waitPlay: return true
            default: continue
            }
        }
        return false
    }

    private func quantize(_ T: Int) -> Int {
        let grid = QuantizeGrid(rawValue: params.grid.load(ordering: .relaxed)) ?? .cycle
        let unit = grid == .beat ? Double(cycleLen) / Double(beatsPerCycle) : Double(cycleLen)
        let k = (Double(T - cycleOrigin) / unit).rounded(.down)
        let prev = cycleOrigin + Int((k * unit).rounded())
        if T - prev <= tolerance { return prev }
        return cycleOrigin + Int(((k + 1) * unit).rounded())
    }

    private func primary(_ tr: LoopTrack, _ T: Int) {
        switch tr.phase {
        case .empty:
            startRecording(tr, T)
        case .waitRec:
            cancelRecording(tr)
        case .recording:
            if tr.recEndT == Int.max {
                let action = RecAction(rawValue: params.recAction.load(ordering: .relaxed)) ?? .recToDub
                endRecording(tr, T, action: action)
            } else if tr.dubAfterRec {
                cancelDubAfterRec(tr)
            } else {
                scheduleDubAfterRec(tr)
            }
        case .playing:
            if tr.stopping || tr.stopAtT != Int.max {
                tr.stopping = false
                tr.stopAtT = Int.max
                tr.eventT = nextEvent(tr)
                updateGate(tr, step: fastStep)
                return
            }
            if tr.dubbing { endDub(tr, T) } else { startDub(tr, T) }
        case .stopped:
            play(tr, T)
        case .waitPlay:
            tr.phase = .stopped
            tr.eventT = Int.max
        }
    }

    private func startRecording(_ tr: LoopTrack, _ T: Int) {
        let fixed = params.tempoMode.load(ordering: .relaxed) == TempoMode.fixed.rawValue
        if fixed && cycleLen == 0 { cycleLen = fixedCycleFrames() }
        var S = T
        if syncOn && cycleLen > 0 {
            if !transportActive(except: tr) {
                if fixed && params.countIn.load(ordering: .relaxed) {
                    let bar = cycleLen / max(1, params.barsPerCycle.load(ordering: .relaxed))
                    S = T + bar
                    countInUntil = S
                }
                cycleOrigin = S
            } else {
                S = quantize(T)
            }
        }
        // the writer can only reach back as far as the input history
        let earliest = now - (LoopEngine.historyFrames - latency - 2 * LoopEngine.maxFrames - tr.xfade)
        S = max(S, earliest)

        tr.resetContentState()
        tr.length = 0
        tr.startT = S
        let p = params.tracks[tr.index]
        tr.pushSeg(WriterSeg(kind: .firstPass, startT: S, endT: Int.max, trackStartT: S, length: 0,
                             inL: p.inputL.load(ordering: .relaxed), inR: p.inputR.load(ordering: .relaxed),
                             undoBuf: -1, count: 0))
        tr.phase = S > now ? .waitRec : .recording
        tr.gate = 0
        tr.gateTarget = 0
        tr.eventT = nextEvent(tr)
        tr.contentVersion += 1
    }

    private func cancelRecording(_ tr: LoopTrack) {
        tr.resetContentState()
        tr.phase = .empty
        tr.length = 0
        tr.contentVersion += 1
        if !tracks.contains(where: { $0.phase == .waitRec }) { countInUntil = Int.min }
        resetCycleIfIdle()
    }

    private func endRecording(_ tr: LoopTrack, _ T: Int, action: RecAction) {
        let S = tr.startT
        var E: Int
        if syncOn && cycleLen > 0 {
            let el = max(0, T - S)
            let nC = el / cycleLen
            let r = el - nC * cycleLen
            E = (nC >= 1 && r <= tolerance) ? S + nC * cycleLen : S + (nC + 1) * cycleLen
            while E - S > tr.capacity && E - S > cycleLen { E -= cycleLen }
            if E - S > tr.capacity { E = S + tr.capacity }
        } else {
            E = max(T, S)
            if E - S < minLoop { cancelRecording(tr); return }
            E = min(E, S + tr.capacity)
            if cycleLen == 0 {
                cycleLen = E - S
                cycleOrigin = S
            }
        }
        tr.length = E - S
        tr.recEndT = E
        if tr.segCount > 0 {
            let li = tr.lastSegIndex
            if tr.segs[li].kind == .firstPass { tr.segs[li].endT = E }
        }
        if action == .recToDub { scheduleDubAfterRec(tr) }
        tr.eventT = nextEvent(tr)
        if E <= now { fire(tr, at: now) }
    }

    private func scheduleDubAfterRec(_ tr: LoopTrack) {
        guard tr.phase == .recording, tr.recEndT != Int.max, !tr.dubAfterRec else { return }
        if beginDubSegment(tr, start: tr.recEndT) { tr.dubAfterRec = true }
    }

    private func cancelDubAfterRec(_ tr: LoopTrack) {
        guard tr.dubAfterRec, tr.segCount > 0 else { return }
        let li = tr.lastSegIndex
        if tr.segs[li].kind != .firstPass && tr.segs[li].count == 0 {
            let b = tr.segs[li].undoBuf
            tr.dropLastSeg()
            if b >= 0 && tr.undoTop > 0 && tr.undoStack[tr.undoTop - 1].buf == b { tr.undoTop -= 1 }
        }
        tr.dubAfterRec = false
    }

    /// Queues an overdub/replace segment starting at `start`. Returns false if it could not be queued.
    @discardableResult
    private func beginDubSegment(_ tr: LoopTrack, start: Int) -> Bool {
        guard tr.length > 0 else { return false }
        if tr.swapActive { finishSwapNow(tr) }
        tr.opsCount = 0
        var s = start
        if tr.segCount > 0 {
            let last = tr.segs[tr.lastSegIndex]
            if last.endT == Int.max && last.kind != .firstPass { return false }
            if last.kind != .firstPass || last.endT != Int.max { s = max(s, last.endT) }
        }
        tr.redoTop = 0
        tr.toggleRedoNext = false
        let b = tr.allocUndoBuf()
        let p = params.tracks[tr.index]
        let kind: WriterSeg.Kind = params.dubMode.load(ordering: .relaxed) == DubMode.replace.rawValue ? .replace : .overdub
        let ok = tr.pushSeg(WriterSeg(kind: kind, startT: s, endT: Int.max, trackStartT: tr.startT, length: tr.length,
                                      inL: p.inputL.load(ordering: .relaxed), inR: p.inputR.load(ordering: .relaxed),
                                      undoBuf: b, count: 0))
        if ok && b >= 0 { tr.pushUndo(UndoEntry(buf: b, start: pmod(s - tr.startT, tr.length), len: 0)) }
        return ok
    }

    private func startDub(_ tr: LoopTrack, _ T: Int) {
        if beginDubSegment(tr, start: T) { tr.dubbing = true }
    }

    private func endDub(_ tr: LoopTrack, _ T: Int) {
        tr.dubbing = false
        guard tr.segCount > 0 else { return }
        let li = tr.lastSegIndex
        if tr.segs[li].kind != .firstPass && tr.segs[li].endT == Int.max {
            tr.segs[li].endT = max(T, tr.segs[li].startT)
        }
    }

    private func play(_ tr: LoopTrack, _ T: Int) {
        guard tr.length > 0 else { return }
        var B = T
        if syncOn && cycleLen > 0 {
            if transportActive(except: tr) { B = quantize(T) } else { cycleOrigin = T }
        }
        tr.startT = B
        tr.stopAtT = Int.max
        tr.stopping = false
        if B <= now {
            tr.phase = .playing
            tr.gate = 0
            updateGate(tr, step: fastStep)
            tr.eventT = nextEvent(tr)
        } else {
            tr.phase = .waitPlay
            tr.eventT = B
        }
    }

    private func stop(_ tr: LoopTrack, _ T: Int) {
        switch tr.phase {
        case .waitRec:
            cancelRecording(tr)
        case .recording:
            if tr.recEndT == Int.max {
                endRecording(tr, T, action: .recToPlay)
            } else if tr.dubAfterRec {
                cancelDubAfterRec(tr)
            }
            if tr.phase == .recording {
                tr.stopAtT = tr.recEndT
            } else if tr.phase == .playing {
                beginStop(tr, step: fastStep)
            }
        case .playing:
            if tr.dubbing { endDub(tr, T) }
            if tr.stopping {
                tr.gateStep = fastStep   // second press while fading: stop now
                return
            }
            switch StopMode(rawValue: params.stopMode.load(ordering: .relaxed)) ?? .immediate {
            case .immediate:
                beginStop(tr, step: fastStep)
            case .fadeOut:
                let frames = Double(params.fadeOutMs.load(ordering: .relaxed)) / 1000 * sampleRate
                beginStop(tr, step: 1 / Float(max(1, frames)))
            case .loopEnd:
                if tr.stopAtT != Int.max {
                    tr.stopAtT = Int.max
                    beginStop(tr, step: fastStep)
                } else {
                    let el = pmod(T - tr.startT, tr.length)
                    tr.stopAtT = max(now, T - el + tr.length)
                }
            }
            tr.eventT = nextEvent(tr)
        case .waitPlay:
            tr.phase = .stopped
            tr.eventT = Int.max
        default:
            break
        }
    }

    private func beginStop(_ tr: LoopTrack, step: Float) {
        tr.stopping = true
        tr.stopAtT = Int.max
        updateGate(tr, step: step)
        tr.eventT = nextEvent(tr)
    }

    private func updateGate(_ tr: LoopTrack, step: Float) {
        tr.gateTarget = (tr.muted || tr.stopping) ? 0 : 1
        tr.gateStep = step
    }

    private func clear(_ tr: LoopTrack) {
        if tr.phase == .playing && tr.length > 0 && tr.gate > 0 {
            tr.tailGate = tr.gate
            tr.tailLen = tr.length
            tr.tailStartT = tr.startT
        }
        tr.resetContentState()
        tr.phase = .empty
        tr.length = 0
        tr.gate = 0
        tr.gateTarget = 0
        tr.contentVersion += 1
    }

    private func resetCycleIfIdle() {
        if tracks.allSatisfy({ $0.phase == .empty }) {
            cycleLen = 0
            countInUntil = Int.min
        }
    }

    private func undo(_ tr: LoopTrack, _ T: Int, viaHold: Bool, op: TrackOp) {
        switch tr.phase {
        case .waitRec, .recording:
            // A long press must never throw away a take (the pedal may simply be held while
            // starting or ending a recording). Only an explicit undo cancels a recording.
            if !viaHold && tr.recEndT == Int.max {
                cancelRecording(tr)
                resetCycleIfIdle()
            }
            return
        case .empty:
            return
        default: break
        }
        if tr.dubbing, tr.segCount > 0 {
            let dubStart = tr.segs[tr.lastSegIndex].startT
            // Hardware-style "hold to undo": the press that began this hold also started
            // the current overdub, so throw that pass away and undo the previous one.
            let startedByThisPress = viaHold && dubStart >= T - 2 * curFrames
            endDub(tr, T)
            if startedByThisPress { tr.pushOp(.cancelTop) }
        }
        tr.pushOp(op)
    }

    private func allStartStop(_ T: Int) {
        let running = tracks.contains { tr in
            switch tr.phase {
            case .waitRec, .recording, .waitPlay: return true
            case .playing: return !tr.stopping
            default: return false
            }
        }
        if running {
            for tr in tracks {
                switch tr.phase {
                case .waitRec: cancelRecording(tr)
                case .waitPlay: tr.phase = .stopped; tr.eventT = Int.max
                case .recording: stop(tr, T)
                case .playing:
                    if tr.dubbing { endDub(tr, T) }
                    beginStop(tr, step: fastStep)
                default: break
                }
            }
            countInUntil = Int.min
        } else {
            var started = false
            for tr in tracks where tr.phase == .stopped && tr.length > 0 {
                tr.startT = T
                tr.stopping = false
                tr.stopAtT = Int.max
                tr.phase = .playing
                tr.gate = 0
                updateGate(tr, step: fastStep)
                tr.eventT = nextEvent(tr)
                started = true
            }
            if started && cycleLen > 0 { cycleOrigin = T }
        }
    }

    // MARK: - Scheduled transitions

    private func nextEvent(_ tr: LoopTrack) -> Int {
        switch tr.phase {
        case .waitRec, .waitPlay: return tr.startT
        case .recording: return tr.recEndT
        case .playing: return tr.stopAtT
        default: return Int.max
        }
    }

    private func fire(_ tr: LoopTrack, at t: Int) {
        var guardCount = 0
        while tr.eventT <= t && guardCount < 4 {
            guardCount += 1
            switch tr.phase {
            case .waitRec:
                tr.phase = .recording
            case .recording:
                if t >= tr.recEndT {
                    tr.phase = .playing
                    tr.dubbing = tr.dubAfterRec
                    tr.dubAfterRec = false
                    tr.recEndT = Int.max
                    tr.gate = tr.muted ? 0 : 1
                    tr.gateTarget = tr.gate
                    tr.contentVersion += 1
                }
            case .waitPlay:
                tr.phase = .playing
                tr.gate = 0
                updateGate(tr, step: fastStep)
            case .playing:
                if t >= tr.stopAtT { beginStop(tr, step: fastStep) }
            default:
                break
            }
            tr.eventT = nextEvent(tr)
        }
        if tr.eventT <= t { tr.eventT = Int.max }
    }

    // MARK: - Writer (latency-compensated recording from input history)

    private func runWriter(_ tr: LoopTrack, F: Int, n: Int) {
        let avail = F + n - latency
        while tr.segCount > 0 {
            let si = tr.segHead
            var seg = tr.segs[si]
            let stopAt = min(avail, seg.endT)
            if tr.wNextT < stopAt {
                write(tr, &seg, from: tr.wNextT, to: stopAt)
                tr.wNextT = stopAt
                tr.contentVersion += 1
            }
            tr.segs[si] = seg
            if tr.wNextT >= seg.endT {
                finalize(tr, seg)
                tr.popSeg()
                continue
            }
            break
        }
    }

    private func write(_ tr: LoopTrack, _ seg: inout WriterSeg, from: Int, to: Int) {
        let H = LoopEngine.historyFrames
        let mask = histMask
        let D = latency
        let cl = (seg.inL >= 0 && seg.inL < EngineStatus.maxInputs) ? seg.inL : 0
        let cr = (seg.inR >= 0 && seg.inR < EngineStatus.maxInputs) ? seg.inR : cl
        let hl = history + cl * H
        let hr = history + cr * H
        let bL = tr.bufL, bR = tr.bufR

        if seg.kind == .firstPass {
            var t = from
            while t < to {
                let p = t - seg.startT
                if p >= tr.capacity { break }
                if p == 0 {
                    let X = tr.xfade
                    for i in 0..<X {
                        let hi = (seg.startT - X + i + D) & mask
                        tr.preL[i] = hl[hi]
                        tr.preR[i] = hr[hi]
                    }
                }
                if p >= 0 {
                    let hi = (t + D) & mask
                    bL[p] = hl[hi]
                    bR[p] = hr[hi]
                }
                t += 1
            }
            seg.count = max(seg.count, to - seg.startT)
            return
        }

        let L = seg.length
        guard L > 0 else { return }
        var pos = pmod(from - seg.trackStartT, L)
        let b = seg.undoBuf
        let uL = b >= 0 ? tr.undoL[b] : bL
        let uR = b >= 0 ? tr.undoR[b] : bR
        let ramp = rampLen
        let rampF = Float(ramp)
        let replace = seg.kind == .replace
        for t in from..<to {
            if b >= 0 && seg.count < L {
                uL[pos] = bL[pos]
                uR[pos] = bR[pos]
            }
            seg.count += 1
            var g: Float = 1
            let a = t - seg.startT
            if a < ramp { g = Float(a + 1) / rampF }
            if seg.endT != Int.max {
                let e = seg.endT - t
                if e < ramp { g = min(g, Float(e) / rampF) }
            }
            let hi = (t + D) & mask
            let xl = hl[hi], xr = hr[hi]
            if replace {
                bL[pos] += (xl - bL[pos]) * g
                bR[pos] += (xr - bR[pos]) * g
            } else {
                bL[pos] += xl * g
                bR[pos] += xr * g
            }
            pos += 1
            if pos == L { pos = 0 }
        }
    }

    private func finalize(_ tr: LoopTrack, _ seg: WriterSeg) {
        if seg.kind == .firstPass {
            // Crossfade the loop tail into what was playing just before the loop started,
            // so the wrap from the last sample to the first sample is seamless.
            let L = tr.length
            guard L > 0 else { return }
            let X = min(tr.xfade, L / 4)
            for i in 0..<X {
                let idx = L - X + i
                let w = Float(i + 1) / Float(X + 1)
                tr.bufL[idx] = tr.bufL[idx] * (1 - w) + tr.preL[i] * w
                tr.bufR[idx] = tr.bufR[idx] * (1 - w) + tr.preR[i] * w
            }
        } else if seg.undoBuf >= 0 {
            for i in 0..<tr.undoTop where tr.undoStack[i].buf == seg.undoBuf {
                tr.undoStack[i].len = min(seg.count, seg.length)
            }
        }
        tr.contentVersion += 1
    }

    // MARK: - Undo / redo jobs

    private func runJobs(_ tr: LoopTrack) {
        if tr.swapActive { swapChunk(tr, budget: 65536) }
        while !tr.swapActive && tr.opsCount > 0 && tr.segCount == 0 {
            switch tr.popOp() {
            case .toggle:
                if tr.toggleRedoNext && tr.redoTop > 0 { startRedo(tr) } else if tr.undoTop > 0 { startUndo(tr) }
            case .undo:
                if tr.undoTop > 0 { startUndo(tr) }
            case .redo:
                if tr.redoTop > 0 { startRedo(tr) }
            case .cancelTop:
                if tr.undoTop > 0 {
                    tr.undoTop -= 1
                    startSwap(tr, tr.undoStack[tr.undoTop], then: 3)
                }
            }
            if tr.swapActive { swapChunk(tr, budget: 65536) }
        }
    }

    private func startUndo(_ tr: LoopTrack) {
        tr.undoTop -= 1
        tr.toggleRedoNext = true
        startSwap(tr, tr.undoStack[tr.undoTop], then: 1)
    }

    private func startRedo(_ tr: LoopTrack) {
        tr.redoTop -= 1
        tr.toggleRedoNext = false
        startSwap(tr, tr.redoStack[tr.redoTop], then: 2)
    }

    private func startSwap(_ tr: LoopTrack, _ e: UndoEntry, then: Int) {
        tr.swapEntry = e
        tr.swapDone = 0
        tr.swapThen = then
        guard e.len > 0, tr.length > 0 else { completeSwap(tr); return }
        // start swapping at the playhead so the audible region flips first
        let p = tr.phase == .playing ? pmod(now - tr.startT, tr.length) : 0
        let k = pmod(p - e.start, tr.length)
        tr.swapRot = k < e.len ? k : 0
        tr.swapActive = true
    }

    private func swapChunk(_ tr: LoopTrack, budget: Int) {
        let e = tr.swapEntry
        let L = tr.length
        guard L > 0, e.len > 0 else { completeSwap(tr); return }
        let cnt = min(budget, e.len - tr.swapDone)
        var rel = (tr.swapRot + tr.swapDone) % e.len
        var pos = (e.start + rel) % L
        let bL = tr.bufL, bR = tr.bufR
        let uL = tr.undoL[e.buf], uR = tr.undoR[e.buf]
        for _ in 0..<cnt {
            let a = bL[pos]; bL[pos] = uL[pos]; uL[pos] = a
            let c = bR[pos]; bR[pos] = uR[pos]; uR[pos] = c
            pos += 1
            if pos == L { pos = 0 }
            rel += 1
            if rel == e.len { rel = 0; pos = e.start }
        }
        tr.swapDone += cnt
        if tr.swapDone >= e.len { completeSwap(tr) }
    }

    private func finishSwapNow(_ tr: LoopTrack) {
        while tr.swapActive { swapChunk(tr, budget: Int.max / 2) }
    }

    private func completeSwap(_ tr: LoopTrack) {
        tr.swapActive = false
        switch tr.swapThen {
        case 1: tr.pushRedo(tr.swapEntry)
        case 2: tr.pushUndo(tr.swapEntry)
        default: break
        }
        tr.contentVersion += 1
    }

    // MARK: - Mixing

    private func mixMonitor(inputs: UnsafePointer<UnsafeMutablePointer<Float>>, ic: Int, n: Int) {
        guard params.monitorEnabled.load(ordering: .relaxed), ic > 0 else { return }
        let lvl = params.monitorLevel.load()
        var seen = 0
        for tr in tracks {
            let p = params.tracks[tr.index]
            let mode = MonitorMode(rawValue: p.monitor.load(ordering: .relaxed)) ?? .off
            let on: Bool
            switch mode {
            case .off: on = false
            case .on: on = true
            case .auto: on = tr.index == selected || tr.phase == .recording || tr.phase == .waitRec || tr.dubbing
            }
            if !on { continue }
            let l = p.inputL.load(ordering: .relaxed)
            var r = p.inputR.load(ordering: .relaxed)
            guard l >= 0 && l < ic else { continue }
            if r >= ic { r = -1 }
            var dup = false
            for i in 0..<seen where monSeenL[i] == l && monSeenR[i] == r { dup = true }
            if dup || seen >= LoopEngine.trackCount { continue }
            monSeenL[seen] = l
            monSeenR[seen] = r
            seen += 1
            let a = inputs[l]
            let b = r >= 0 ? inputs[r] : inputs[l]
            for k in 0..<n {
                mixL[k] += a[k] * lvl
                mixR[k] += b[k] * lvl
            }
        }
    }

    private func renderTrack(_ tr: LoopTrack, F: Int, n: Int) {
        let p = params.tracks[tr.index]
        let vol = p.volume.load()
        let pan = max(-1, min(1, p.pan.load()))
        let tL = vol * min(1, 1 - pan)
        let tR = vol * min(1, 1 + pan)
        let gL0 = tr.volL, gR0 = tr.volR
        let dL = (tL - gL0) / Float(n), dR = (tR - gR0) / Float(n)
        tr.volL = tL
        tr.volR = tR

        var pk: Float = 0
        var i = 0
        while i < n {
            let t = F + i
            if tr.eventT <= t { fire(tr, at: t) }
            let end = tr.eventT < F + n ? max(i + 1, tr.eventT - F) : n
            if tr.phase == .playing && tr.length > 0 {
                let L = tr.length
                var pos = pmod(t - tr.startT, L)
                var g = tr.gate
                let gt = tr.gateTarget
                let step = tr.gateStep
                let bL = tr.bufL, bR = tr.bufR
                for k in i..<end {
                    if g < gt { g = min(gt, g + step) } else if g > gt { g = max(gt, g - step) }
                    let fk = Float(k)
                    let sl = bL[pos] * g * (gL0 + dL * fk)
                    let sr = bR[pos] * g * (gR0 + dR * fk)
                    mixL[k] += sl
                    mixR[k] += sr
                    pk = max(pk, max(abs(sl), abs(sr)))
                    pos += 1
                    if pos == L { pos = 0 }
                }
                tr.gate = g
                if tr.stopping && g <= 0 {
                    tr.phase = .stopped
                    tr.stopping = false
                    tr.stopAtT = Int.max
                    tr.dubbing = false
                    tr.eventT = Int.max
                }
            }
            i = end
        }

        if tr.tailGate > 0 && tr.tailLen > 0 {
            let L = min(tr.tailLen, tr.capacity)
            var pos = pmod(F - tr.tailStartT, L)
            var g = tr.tailGate
            for k in 0..<n {
                g -= fastStep
                if g <= 0 { g = 0; break }
                mixL[k] += tr.bufL[pos] * g * (gL0 + dL * Float(k))
                mixR[k] += tr.bufR[pos] * g * (gR0 + dR * Float(k))
                pos += 1
                if pos == L { pos = 0 }
            }
            tr.tailGate = g
        }
        tr.peak = max(tr.peak, pk)
    }

    private func renderClick(F: Int, n: Int) {
        guard cycleLen > 0 else { clickEnv = 0; return }
        let mode = ClickMode(rawValue: params.clickMode.load(ordering: .relaxed)) ?? .off
        let countingIn = F < countInUntil
        var active = false
        switch mode {
        case .off: active = false
        case .countInOnly: active = countingIn
        case .on: active = countingIn || transportActive(except: nil)
        }
        let level = params.clickLevel.load()
        let bpb = max(1, params.beatsPerBar.load(ordering: .relaxed))
        let beatLen = Double(cycleLen) / Double(beatsPerCycle)
        var idx = Int((Double(F - cycleOrigin) / beatLen).rounded(.up))
        var bt = cycleOrigin + Int((Double(idx) * beatLen).rounded())
        if bt < F { idx += 1; bt = cycleOrigin + Int((Double(idx) * beatLen).rounded()) }
        for k in 0..<n {
            if active && F + k == bt {
                let accent = pmod(idx, bpb) == 0
                clickInc = Float(2 * Double.pi * (accent ? 1760 : 1175) / sampleRate)
                clickEnv = accent ? 1 : 0.6
                clickPhase = 0
                idx += 1
                bt = cycleOrigin + Int((Double(idx) * beatLen).rounded())
            }
            if clickEnv > 0.0005 {
                let s = sinf(clickPhase) * clickEnv * level
                clkL[k] += s
                clkR[k] += s
                clickPhase += clickInc
                clickEnv *= clickDecay
            }
        }
    }

    // MARK: - Status

    private func publish() {
        let t = now
        for tr in tracks {
            let s = status.tracks[tr.index]
            s.phase.store(tr.phase.rawValue, ordering: .relaxed)
            s.dubbing.store(tr.dubbing || (tr.phase == .recording && tr.dubAfterRec), ordering: .relaxed)
            s.muted.store(tr.muted, ordering: .relaxed)
            s.stopping.store(tr.stopping || tr.stopAtT != Int.max, ordering: .relaxed)
            s.length.store(tr.length, ordering: .relaxed)
            var pos = 0
            switch tr.phase {
            case .playing: pos = tr.length > 0 ? pmod(t - tr.startT, tr.length) : 0
            case .recording: pos = max(0, t - tr.startT)
            default: pos = 0
            }
            s.position.store(pos, ordering: .relaxed)
            s.waitFrames.store(tr.eventT == Int.max ? 0 : max(0, tr.eventT - t), ordering: .relaxed)
            s.undoCount.store(tr.undoTop, ordering: .relaxed)
            s.redoCount.store(tr.redoTop, ordering: .relaxed)
            s.contentVersion.store(tr.contentVersion, ordering: .relaxed)
            s.peak.raise(tr.peak)
            tr.peak = 0
        }
        status.cycleLength.store(cycleLen, ordering: .relaxed)
        let bpc = beatsPerCycle
        status.beatsPerCycle.store(bpc, ordering: .relaxed)
        if cycleLen > 0 {
            let cp = pmod(t - cycleOrigin, cycleLen)
            status.cyclePosition.store(cp, ordering: .relaxed)
            status.beatIndex.store(min(bpc - 1, Int(Double(cp) / (Double(cycleLen) / Double(bpc)))), ordering: .relaxed)
        } else {
            status.cyclePosition.store(0, ordering: .relaxed)
            status.beatIndex.store(-1, ordering: .relaxed)
        }
        status.countingIn.store(t < countInUntil, ordering: .relaxed)
        status.transportActive.store(transportActive(except: nil), ordering: .relaxed)
        status.selected.store(selected, ordering: .relaxed)
        status.roundTripFrames.store(latency, ordering: .relaxed)
        status.bufferFrames.store(curFrames, ordering: .relaxed)
    }
}
