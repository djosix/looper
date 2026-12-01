import Foundation

// Offline tests for LoopEngine: simulated audio blocks, device latency and timestamped presses.
// One host tick == one frame, so press times are exact transport frames.

let sr = 48000.0
let D = 600          // round-trip latency (frames)
let Lo = 300         // output latency (frames)
let block = 256
let hostOffset: UInt64 = 1_000_000

final class Sim {
    let params = EngineParams(trackCount: LoopEngine.trackCount)
    let status = EngineStatus(trackCount: LoopEngine.trackCount)
    let queue = CommandQueue()
    let engine: LoopEngine
    var played: [Int: Float] = [:]          // performer plays an impulse at transport time t
    var pending: [(due: Int, cmd: EngineCommand)] = []
    var out: [Float] = []
    var F = 0
    let inL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let inR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let outL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let outR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    let ins = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
    let outs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
    var noise = false
    var rng = SystemRandomNumberGenerator()

    init(maxSeconds: Double = 30) {
        engine = LoopEngine(sampleRate: sr, maxSeconds: maxSeconds, params: params, status: status, queue: queue)
        engine.ticksPerSecond = sr
        engine.configure(inputCount: 2, outputCount: 2, roundTripFrames: D, outputLatencyFrames: Lo)
        params.lateToleranceMs.store(120, ordering: .relaxed)
        params.recAction.store(RecAction.recToPlay.rawValue, ordering: .relaxed)
        for p in params.tracks {
            p.monitor.store(MonitorMode.off.rawValue, ordering: .relaxed)
            p.inputL.store(0, ordering: .relaxed)
            p.inputR.store(1, ordering: .relaxed)
        }
        ins[0] = inL; ins[1] = inR
        outs[0] = outL; outs[1] = outR
    }

    /// Press heard-aligned at transport time t (the engine sees it after the output latency).
    func press(_ kind: CommandKind, _ track: Int, at t: Int, holdFiredAt: Int? = nil) {
        let host = UInt64(t + Lo) + hostOffset
        let due = holdFiredAt.map { $0 + Lo } ?? (t + Lo)
        pending.append((due, EngineCommand(kind: kind, track: track, hostTime: host, viaHold: holdFiredAt != nil)))
    }

    func run(until end: Int) {
        while F < end {
            let n = block
            for k in 0..<n {
                let j = F + k
                let v = played[j - D] ?? 0
                inL[k] = v + (noise ? Float.random(in: -0.1...0.1, using: &rng) : 0)
                inR[k] = v
            }
            pending.sort { $0.due < $1.due }
            while let p = pending.first, p.due <= F {
                queue.push(p.cmd)
                pending.removeFirst()
            }
            engine.process(frames: n, inputs: ins, inputCount: 2, outputs: outs, outputCount: 2,
                           hostNow: UInt64(F) + hostOffset)
            for k in 0..<n { out.append(outL[k]) }
            F += n
        }
    }

    func phase(_ i: Int) -> TrackPhase { TrackPhase(rawValue: status.tracks[i].phase.load(ordering: .relaxed))! }
    func length(_ i: Int) -> Int { status.tracks[i].length.load(ordering: .relaxed) }
}

var failures = 0
func check(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if cond { print("  ok   \(msg)") } else { print("  FAIL \(msg)  (line \(line))"); failures += 1 }
}
func near(_ a: Float, _ b: Float, _ eps: Float = 1e-3) -> Bool { abs(a - b) <= eps }

// MARK: - Scenario

let s = Sim()

print("T1 free first loop, latency compensated")
s.played[10_000] = 0.5
s.played[30_000] = 0.25
s.press(.primary, 0, at: 10_000)
s.press(.primary, 0, at: 58_000)
s.run(until: 160_000)
check(s.length(0) == 48_000, "track 1 length = 48000 (got \(s.length(0)))")
check(s.status.cycleLength.load(ordering: .relaxed) == 48_000, "cycle = 48000")
// The first repeat starts a few ms late: those frames were rendered before the stop press arrived.
check(abs(s.out[58_000]) < 1e-4 && near(s.out[58_000 + 1_000], 0), "first repeat joins in phase once the press is known")
check(near(s.out[106_000], 0.5), "and again (\(s.out[106_000]))")
check(near(s.out[78_000], 0.25), "second hit lands at +48000 (\(s.out[78_000]))")
check(s.out[57_990..<58_000].allSatisfy { abs($0) < 1e-4 }, "no early ghost before loop start")

print("T2 synced track: quantized start, round-up end")
s.played[215_000] = 0.3
s.press(.primary, 1, at: 170_000)
s.run(until: 180_000)
check(s.phase(1) == .waitRec, "waits for next cycle boundary")
s.press(.primary, 1, at: 270_000)
s.run(until: 330_000)
check(s.length(1) == 96_000, "length rounded up to 2 cycles (got \(s.length(1)))")
check(near(s.out[311_000], 0.3), "hit replays at +96000 (\(s.out[311_000]))")

print("T3 late press snaps back to the boundary")
s.played[346_500] = 0.4      // played before the (late) press
s.press(.primary, 2, at: 348_000)
s.press(.primary, 2, at: 395_000)
s.run(until: 460_000)
check(s.length(2) == 48_000, "late stop snapped to 1 cycle (got \(s.length(2)))")
check(near(s.out[442_500], 0.4), "pre-press hit captured from input history (\(s.out[442_500]))")

print("T4 overdub alignment + undo/redo")
s.played[460_000] = 0.2
s.press(.primary, 0, at: 450_000)
s.press(.primary, 0, at: 490_000)
s.run(until: 515_000)
check(near(s.out[508_000], 0.2), "overdub lands on the same loop position (\(s.out[508_000]))")
s.press(.undoRedo, 0, at: 520_000)
s.run(until: 606_000)
check(abs(s.out[604_000]) < 1e-4, "undo removed the overdub (\(s.out[604_000]))")
check(near(s.out[586_000], 0.5), "base loop untouched after undo (\(s.out[586_000]))")
s.press(.undoRedo, 0, at: 610_000)
s.run(until: 655_000)
check(near(s.out[652_000], 0.2), "redo restored it (\(s.out[652_000]))")

print("T5 hold-to-undo (press starts a dub, hold cancels it and undoes the previous pass)")
s.played[665_000] = 0.15
s.press(.primary, 0, at: 660_000)
s.press(.undoRedo, 0, at: 660_000, holdFiredAt: 660_000 + 28_800)
s.run(until: 765_000)
check(abs(s.out[748_000]) < 1e-4, "previous pass undone (\(s.out[748_000]))")
check(abs(s.out[761_000]) < 1e-4, "brief pass discarded (\(s.out[761_000]))")
check(s.status.tracks[0].redoCount.load(ordering: .relaxed) == 1, "one redo level available")
check(s.status.tracks[0].undoCount.load(ordering: .relaxed) == 0, "no undo level left")

print("T6 stop then quantized play")
s.press(.stop, 2, at: 770_000)
s.press(.primary, 2, at: 790_000)
s.run(until: 800_000)
check(s.phase(2) == .waitPlay, "waits for boundary")
s.run(until: 830_000)
check(near(s.out[826_500], 0.4), "restarts at the boundary from loop start (\(s.out[826_500]))")

print("T7 ALL STOP / ALL START")
s.press(.allStartStop, -1, at: 900_000)
s.run(until: 950_000)
check(s.out[905_000..<950_000].allSatisfy { abs($0) < 1e-5 }, "silence after all stop")
check((0..<3).allSatisfy { s.phase($0) == .stopped }, "all stopped")
s.press(.allStartStop, -1, at: 950_000)
s.run(until: 1_000_000)
check(near(s.out[998_500], 0.4), "all start is immediate, phase from the press (\(s.out[998_500]))")
check(near(s.out[998_000], 0.5), "track 1 back in phase (\(s.out[998_000]))")
check(near(s.out[963_000], 0.3), "track 2 started together (\(s.out[963_000]))")

print("T8 clear all")
s.press(.clearAll, -1, at: 1_000_000)
s.run(until: 1_010_000)
check((0..<8).allSatisfy { s.phase($0) == .empty }, "all empty")
check(s.status.cycleLength.load(ordering: .relaxed) == 0, "cycle reset")
check(s.out[1_002_000..<1_010_000].allSatisfy { abs($0) < 1e-5 }, "silent")

print("T9 fixed tempo + count-in + click")
s.params.tempoMode.store(TempoMode.fixed.rawValue, ordering: .relaxed)
s.params.bpmMilli.store(120_000, ordering: .relaxed)
s.params.clickMode.store(ClickMode.countInOnly.rawValue, ordering: .relaxed)
s.played[1_200_000] = 0.6
s.press(.primary, 0, at: 1_100_000)
s.run(until: 1_150_000)
check(s.status.countingIn.load(ordering: .relaxed), "counting in")
check(s.phase(0) == .waitRec, "waiting for count-in")
check(s.out[1_124_000..<1_124_200].contains { abs($0) > 0.05 }, "click on beat 2 of count-in")
s.press(.primary, 0, at: 1_302_000)
s.run(until: 1_400_000)
check(s.length(0) == 192_000, "fixed cycle 96000 x 2 (got \(s.length(0)))")
check(near(s.out[1_392_000], 0.6, 2e-3), "hit replays at +192000 (\(s.out[1_392_000]))")
s.press(.clearAll, -1, at: 1_400_000)
s.params.tempoMode.store(TempoMode.free.rawValue, ordering: .relaxed)
s.params.clickMode.store(ClickMode.off.rawValue, ordering: .relaxed)
s.run(until: 1_410_000)

print("T10 rec->dub default, replace mode, seam crossfade continuity")
s.params.recAction.store(RecAction.recToDub.rawValue, ordering: .relaxed)
s.played[1_500_000] = 0.5
s.press(.primary, 3, at: 1_500_000)
s.press(.primary, 3, at: 1_548_000)         // -> overdub
s.played[1_560_000] = 0.1
s.press(.primary, 3, at: 1_590_000)         // -> play
s.run(until: 1_660_000)
check(s.length(3) == 48_000, "length")
check(near(s.out[1_596_000], 0.5), "base hit")
check(near(s.out[1_608_000], 0.1), "dub-after-record captured (\(s.out[1_608_000]))")
check(s.status.tracks[3].undoCount.load(ordering: .relaxed) == 1, "dub pass is undoable")
s.params.dubMode.store(DubMode.replace.rawValue, ordering: .relaxed)
s.press(.primary, 3, at: 1_643_000)          // replace pass over pos 0
s.press(.primary, 3, at: 1_650_000)
s.run(until: 1_700_000)
check(abs(s.out[1_692_000]) < 1e-4, "replace erased the old hit (\(s.out[1_692_000]))")
s.params.dubMode.store(DubMode.overdub.rawValue, ordering: .relaxed)
s.press(.clearAll, -1, at: 1_700_000)
s.run(until: 1_710_000)

print("T11 randomized stress (ASan build catches out-of-bounds)")
let fuzz = Sim(maxSeconds: 6)
fuzz.noise = true
var rng = SystemRandomNumberGenerator()
let kinds: [CommandKind] = [.primary, .primary, .primary, .stop, .mute, .undoRedo, .undo, .redo, .clear,
                            .select, .selectNext, .allStartStop, .clearAll]
var t = 2_000
for _ in 0..<4000 {
    t += Int.random(in: 50...30_000, using: &rng)
    let k = kinds.randomElement(using: &rng)!
    let hold = Int.random(in: 0..<6, using: &rng) == 0
    fuzz.press(k, Int.random(in: -1..<8, using: &rng), at: t, holdFiredAt: hold ? t + 28_800 : nil)
    if Int.random(in: 0..<20, using: &rng) == 0 {
        fuzz.params.sync.store(Bool.random(using: &rng), ordering: .relaxed)
        fuzz.params.grid.store(Int.random(in: 0...1, using: &rng), ordering: .relaxed)
        fuzz.params.recAction.store(Int.random(in: 0...1, using: &rng), ordering: .relaxed)
        fuzz.params.dubMode.store(Int.random(in: 0...1, using: &rng), ordering: .relaxed)
        fuzz.params.stopMode.store(Int.random(in: 0...2, using: &rng), ordering: .relaxed)
        fuzz.params.tempoMode.store(Int.random(in: 0...1, using: &rng), ordering: .relaxed)
        fuzz.params.clickMode.store(Int.random(in: 0...2, using: &rng), ordering: .relaxed)
        fuzz.params.latencyOffsetMicros.store(Int.random(in: -5000...20000, using: &rng), ordering: .relaxed)
    }
}
var badState = false
var checkedUntil = 0
while checkedUntil < t + 100_000 {
    checkedUntil += 48_000
    fuzz.run(until: checkedUntil)
    fuzz.out.removeAll(keepingCapacity: true)
    for i in 0..<LoopEngine.trackCount {
        let len = fuzz.length(i)
        let pos = fuzz.status.tracks[i].position.load(ordering: .relaxed)
        let ph = fuzz.phase(i)
        if len > fuzz.engine.tracks[i].capacity || (ph == .playing && (pos < 0 || pos >= max(1, len))) {
            badState = true
        }
    }
}
check(!badState, "invariants held over \(t / 48_000) s of random input")

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
