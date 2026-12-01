import Foundation
import CoreAudio

// Hardware smoke test for the CoreAudio layer. Never enables an input stream, so it needs no
// microphone permission when run from a terminal.
//   1. input buffer list survives channel-count changes (regression: crash on device switch)
//   2. private aggregate device can be created, is hidden from the device list, and is destroyed
//   3. AudioIO + LoopEngine render on a real output-only device and the transport advances

var failed = false
func report(_ ok: Bool, _ msg: String) {
    print(ok ? "  ok   \(msg)" : "  FAIL \(msg)")
    if !ok { failed = true }
}

print("1. input buffer list across device switches")
let probe = AudioIO()
for ch in [1, 2, 1, 8, 32, 2] { probe.prepareInputList(channels: ch, frames: 128) }
report(true, "channel counts 1 -> 2 -> 1 -> 8 -> 32 -> 2")

let devs = AudioSystem.devices()
for d in devs { print("     device: \(d.name) in=\(d.inputChannels) out=\(d.outputChannels) sr=\(d.sampleRate)") }

print("2. aggregate device")
if let mic = devs.first(where: { $0.inputChannels > 0 && $0.outputChannels == 0 }),
   let spk = devs.first(where: { $0.outputChannels > 0 && $0.inputChannels == 0 }) {
    if let agg = AudioSystem.createAggregate(input: mic, output: spk) {
        for _ in 0..<20 where AudioSystem.channelCount(agg, input: false) == 0 { usleep(25_000) }
        let ins = AudioSystem.channelCount(agg, input: true), outs = AudioSystem.channelCount(agg, input: false)
        report(ins == spk.inputChannels + mic.inputChannels && outs == spk.outputChannels + mic.outputChannels,
               "\(mic.name) + \(spk.name): in=\(ins) out=\(outs) inLat=\(AudioSystem.latency(agg, input: true)) outLat=\(AudioSystem.latency(agg, input: false))")
        report(!AudioSystem.devices().contains { $0.id == agg }, "hidden from device list")
        AudioSystem.destroyAggregate(agg)
    } else {
        report(false, "create aggregate")
    }
} else {
    print("  skip (needs an input-only and an output-only device)")
}

print("3. render on an output-only device")
if let out = devs.first(where: { $0.outputChannels > 0 && $0.inputChannels == 0 }) {
    let params = EngineParams(trackCount: LoopEngine.trackCount)
    params.masterVolume.store(0)
    let status = EngineStatus(trackCount: LoopEngine.trackCount)
    let io = AudioIO()
    do {
        let r = try io.open(input: out, output: out, bufferFrames: 128)
        let engine = LoopEngine(sampleRate: r.sampleRate, maxSeconds: 10, params: params, status: status, queue: CommandQueue())
        engine.configure(inputCount: r.inputLabels.count, outputCount: r.outputLabels.count,
                         roundTripFrames: r.roundTripFrames, outputLatencyFrames: r.outputLatencyFrames)
        try io.run(engine: engine)
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        let frames = engine.now
        let cpu = status.cpuLoad.take()
        io.stop()
        report(frames > Int(r.sampleRate), String(format: "%@: %.2f s rendered in 1.5 s, buffer %d, peak CPU %.1f%%",
                                                  out.name, Double(frames) / r.sampleRate, r.bufferFrames, cpu * 100))
    } catch {
        report(false, error.localizedDescription)
    }
} else {
    print("  skip (no output-only device)")
}

print(failed ? "\nSMOKE FAILED" : "\nSMOKE PASSED")
exit(failed ? 1 : 0)
