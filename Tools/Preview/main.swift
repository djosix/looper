import SwiftUI
import AppKit

// Renders ContentView offscreen with fake track states (no audio, no permissions).
// Usage: preview <out.png> [width] [height]. AppKit-backed controls (Menu) render as yellow placeholders.
let args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty else { print("usage: preview <out.png> [width] [height]"); exit(2) }
let width = CGFloat(args.count > 1 ? Double(args[1]) ?? 1400 : 1400)
let height = CGFloat(args.count > 2 ? Double(args[2]) ?? 860 : 860)

MainActor.assumeIsolated {
    let model = AppModel()
    model.route = AudioRoute(deviceName: "MOTU M4", sampleRate: 48000, bufferFrames: 128,
                             inputLabels: ["In 1", "In 2", "In 3", "In 4"], outputLabels: ["Out 1", "Out 2", "Out 3", "Out 4"],
                             inputOffset: 0, outputOffset: 0, roundTripFrames: 300, outputLatencyFrames: 150)
    model.cycleLength = 96000
    model.cyclePosition = 60000
    model.beatIndex = 2
    model.beatsPerCycle = 4
    model.transportActive = true
    model.blink = true
    model.cpu = 0.08
    model.selected = 2
    model.outLevelL = 0.4; model.outLevelR = 0.35
    model.inputLevels[0] = 0.5; model.inputLevels[1] = 0.45
    func wave(_ seed: Double) -> [Float] { (0..<180).map { i in Float(abs(sin(Double(i) * 0.21 + seed)) * (i % 45 < 6 ? 1 : 0.35)) } }
    model.tracks[0] = TrackUI(phase: .playing, length: 96000, position: 60000, undo: 1, level: 0.5)
    model.tracks[1] = TrackUI(phase: .playing, dubbing: true, length: 192000, position: 156000, undo: 2, level: 0.7)
    model.tracks[2] = TrackUI(phase: .recording, position: 140000, level: 0.3)
    model.tracks[3] = TrackUI(phase: .playing, muted: true, length: 96000, position: 60000)
    model.tracks[4] = TrackUI(phase: .stopped, length: 48000)
    model.tracks[5] = TrackUI(phase: .waitRec, waitFrames: 36000)
    for i in [0, 1, 3, 4] { model.waveforms[i] = wave(Double(i)) }
    model.toast = "已對應：CC 64 · ch1 → Track 1 REC/DUB/PLAY"
    let view = ContentView().environment(model).frame(width: width, height: height)
    let r = ImageRenderer(content: view)
    r.scale = 1
    guard let img = r.cgImage else { print("render failed"); exit(1) }
    let rep = NSBitmapImageRep(cgImage: img)
    let out = args[0]
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("wrote \(out)")
}
